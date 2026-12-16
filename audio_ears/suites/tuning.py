"""The tuning (#535): each key sounds at the frequency its scale gives it.

A sine is struck key by key; its frequency is read from the zero crossings
over a quarter of a second of its steady part (analyzers/objective/courses.py,
`periods`), and held against the frequency the scale, the root and the
reference say, worked out here from the scale's own numbers:

    f(key) = ref_hz * 2^((cents(key) - cents(ref_key)) / 1200)

Before #535 the tuning was not connected: every key played 12-TET, and every
check below but the last fails by tens of cents.

Every check names the place in the engine its value comes from.
"""
from __future__ import annotations

import json
import math

import numpy as np

from ..analyzers.objective import courses as co
from ..core.checks import Check, Rig, Takes, recording_map, run_checks
from ..analyzers.objective.spectrum import audible_rms_db
from ..core.levels import LOOP_SILENT_DB
from ..core.reading import Reading, at_most, near
from ..core.transport import TransportAdapter

WHERE = "src/engine/microtuning.zig"

# ParamIDs (src/engine/param.zig).
OSC_WAVE, FILTER_BYPASS = 10, 28
ENV_ATTACK, ENV_DECAY, ENV_SUSTAIN, ENV_RELEASE = 40, 41, 42, 43
TUNING_ROOT, TUNING_REF_NOTE, TUNING_REF_HZ = 372, 373, 374

WAVE_SINE = 0
NOTE_AT_S = 0.08
TAKE_S = 0.75
# The steady part a frequency is read from (after the attack, before the end).
READ_FROM_S, READ_TO_S = 0.25, 0.65

# The white keys of a C major scale of seven just degrees (Scala .scl / .kbm).
MAJOR_SCL = "C major, just\n7\n9/8\n5/4\n4/3\n3/2\n5/3\n15/8\n2/1\n"
WHITE_KBM = "12\n0\n127\n60\n69\n440.0\n7\n0\nx\n1\nx\n2\n3\nx\n4\nx\n5\nx\n6\n"


def _send(rig: Rig, command: dict) -> None:
    rig.adapter.ws_send(json.dumps(command))


def prepare(rig: Rig) -> None:
    """A sine, nothing in its way, the tuning standard."""
    rig.set(OSC_WAVE, WAVE_SINE)
    rig.set(FILTER_BYPASS, 1)
    rig.set(ENV_ATTACK, 0.002)
    rig.set(ENV_DECAY, 0.05)
    rig.set(ENV_SUSTAIN, 1.0)
    rig.set(ENV_RELEASE, 0.01)
    rig.set(TUNING_ROOT, 60)
    rig.set(TUNING_REF_NOTE, 69)
    rig.set(TUNING_REF_HZ, 440.0)
    _send(rig, {"cmd": "tuning_off"})
    rig.settle(0.3)


def strike(rig: Rig, name: str, key: int) -> None:
    def during(started: float) -> None:
        rig.at(started, NOTE_AT_S)
        rig.note_on(key, 100)
        rig.at(started, TAKE_S - 0.05)
        rig.note_off(key)
    rig.record(name, TAKE_S, during=during)
    rig.settle(0.1)


def steady_hz(signal: np.ndarray, sr: int) -> float:
    """The mean frequency of the steady part from its rising zero crossings (0: no tone)."""
    part = signal[int(READ_FROM_S * sr):int(READ_TO_S * sr)]
    edges, _hz = co.periods(part, sr)
    if len(edges) < 3:
        return 0.0
    return (len(edges) - 1) * sr / (edges[-1] - edges[0])


def level_db(signal: np.ndarray, sr: int, audible: bool = False) -> float:
    """The level of the part that is read; `audible`: of what lies above 20 Hz only."""
    part = signal[int(READ_FROM_S * sr):int(READ_TO_S * sr)]
    if audible:
        return audible_rms_db(part, sr)
    rms = float(np.sqrt(np.mean(np.square(part, dtype=np.float64)))) if len(part) else 0.0
    return 20.0 * math.log10(rms) if rms > 0.0 else -200.0


def pitch_reading(takes: Takes, take: str, label: str, want_hz: float, where: str, hint: str) -> list[Reading]:
    mono, sr = takes.mono(take)
    got = steady_hz(mono, sr)
    off = 1200.0 * math.log2(got / want_hz) if got > 0.0 else 1200.0
    return [near(f"{label}: {want_hz:.3f} Hz", off, 0.0, nine=takes.limit(0.1, 0.5), ten=takes.limit(0.02, 0.2),
                 unit="ct", where=where, hint=hint)]


def ratio_hz(ratio: float, of_hz: float) -> float:
    return of_hz * ratio


# ── 1: an equal division of the octave other than 12 ────────────────────

EDO19 = ((69, 0), (70, 1), (72, 3), (88, 19), (50, -19))


def play_edo(rig: Rig) -> None:
    _send(rig, {"cmd": "tuning_load", "factory": "19-EDO"})
    rig.settle(0.3)
    for key, _steps in EDO19:
        strike(rig, f"tuning_edo19_{key}", key)


def judge_edo(takes: Takes) -> list[Reading]:
    readings = []
    for key, steps in EDO19:
        want = 440.0 * 2.0 ** (steps / 19.0)
        readings += pitch_reading(takes, f"tuning_edo19_{key}", f"19-EDO key {key} ({steps:+d} steps from A4)", want,
                                  f"{WHERE} (KeyTable.build, Scale.degree)",
                                  "linear mapping: key root + n plays degree n; A4 is the reference")
    return readings


# ── 2: just intonation on C ─────────────────────────────────────────────

C4_JUST = 440.0 * 3.0 / 5.0  # A is 5/3 above C: C4 = 264 Hz
JUST = ((60, 1.0), (64, 5.0 / 4.0), (67, 3.0 / 2.0), (69, 5.0 / 3.0), (72, 2.0), (71, 15.0 / 8.0))


def play_just(rig: Rig) -> None:
    _send(rig, {"cmd": "tuning_load", "factory": "Just 5-limit"})
    rig.settle(0.3)
    for key, _ratio in JUST:
        strike(rig, f"tuning_just_{key}", key)


def judge_just(takes: Takes) -> list[Reading]:
    readings = []
    for key, ratio in JUST:
        readings += pitch_reading(takes, f"tuning_just_{key}", f"just key {key} ({ratio:.4f} of C4)", C4_JUST * ratio,
                                  f"{WHERE} (FACTORY 'Just 5-limit', parse_pitch)",
                                  "the ratios of the .scl exactly, with A4 at 440 Hz")
    return readings


# ── 3: the reference ────────────────────────────────────────────────────

def play_reference(rig: Rig) -> None:
    rig.set(TUNING_REF_HZ, 432.0)
    rig.settle(0.3)
    strike(rig, "tuning_ref_69", 69)
    strike(rig, "tuning_ref_60", 60)
    rig.set(TUNING_REF_NOTE, 60)
    rig.set(TUNING_REF_HZ, 256.0)
    rig.settle(0.3)
    strike(rig, "tuning_ref_c256_69", 69)


def judge_reference(takes: Takes) -> list[Reading]:
    where = f"{WHERE} (Reference, KeyTable.build) and the parameters 373/374"
    return (pitch_reading(takes, "tuning_ref_69", "A4 = 432 Hz", 432.0, where, "the reference key at the reference frequency")
            + pitch_reading(takes, "tuning_ref_60", "C4 with A4 = 432 Hz", 432.0 * 2.0 ** (-9.0 / 12.0), where,
                            "12-TET from the reference")
            + pitch_reading(takes, "tuning_ref_c256_69", "A4 with C4 = 256 Hz", 256.0 * 2.0 ** (9.0 / 12.0), where,
                            "another reference key"))


# ── 4: a keyboard mapping ───────────────────────────────────────────────

def play_mapping(rig: Rig) -> None:
    _send(rig, {"cmd": "tuning_load", "scl": MAJOR_SCL, "name": "major.scl", "kbm": WHITE_KBM, "kbm_name": "white.kbm"})
    rig.settle(0.3)
    strike(rig, "tuning_map_62", 62)
    strike(rig, "tuning_map_65", 65)
    strike(rig, "tuning_map_61", 61)


def judge_mapping(takes: Takes) -> list[Reading]:
    where = f"{WHERE} (parse_kbm, key_cents) and src/engine/note_route.zig (part_note)"
    black, sr = takes.mono("tuning_map_61")
    # A loop at rest wanders below 20 Hz, up to 8 dB over its noise, and the engine does not.
    level = takes.limit(level_db(black, sr), level_db(black, sr, audible=True))
    return (pitch_reading(takes, "tuning_map_62", "D4, degree 1 (9/8)", C4_JUST * 9.0 / 8.0, where, "a white key plays its degree")
            + pitch_reading(takes, "tuning_map_65", "F4, degree 3 (4/3)", C4_JUST * 4.0 / 3.0, where, "the black keys take no degree")
            + [at_most("C#4, mapped 'x': its level", level, nine=takes.limit(-100.0, LOOP_SILENT_DB),
                       ten=takes.limit(-120.0, LOOP_SILENT_DB - 5.0), unit="dB", where=where,
                       hint="a key the mapping leaves out takes no voice")])


# ── 5: back to standard tuning ──────────────────────────────────────────

def play_off(rig: Rig) -> None:
    _send(rig, {"cmd": "tuning_load", "factory": "Werckmeister III"})
    rig.settle(0.3)
    _send(rig, {"cmd": "tuning_off"})
    rig.settle(0.3)
    strike(rig, "tuning_off_64", 64)
    strike(rig, "tuning_off_69", 69)


def judge_off(takes: Takes) -> list[Reading]:
    where = f"{WHERE} (KeyTable.standard_table) and src/dsp/voice_manager.zig (freq_of)"
    return (pitch_reading(takes, "tuning_off_64", "E4 in 12-TET", co.note_hz(64), where, "standard tuning is 12-TET at A4 = 440 Hz")
            + pitch_reading(takes, "tuning_off_69", "A4 in 12-TET", 440.0, where, "standard tuning is 12-TET at A4 = 440 Hz"))


CHECKS = [
    Check("1-EqualDivision", "hard", play_edo, judge_edo, tuple(f"tuning_edo19_{k}" for k, _ in EDO19),
          about="19-EDO: each key a 19th of an octave, A4 at 440 Hz, an octave 19 keys up and down"),
    Check("2-JustIntonation", "hard", play_just, judge_just, tuple(f"tuning_just_{k}" for k, _ in JUST),
          about="just intonation on C: 5/4, 3/2, 5/3, 15/8 and the octave exactly"),
    Check("3-Reference", "hard", play_reference, judge_reference, ("tuning_ref_69", "tuning_ref_60", "tuning_ref_c256_69"),
          about="the reference key sounds at the reference frequency, the others follow"),
    Check("4-KeyboardMapping", "hard", play_mapping, judge_mapping, ("tuning_map_62", "tuning_map_65", "tuning_map_61"),
          about="a .kbm puts a 7-note scale on the white keys; the black keys are silent"),
    Check("5-StandardAgain", "hard", play_off, judge_off, ("tuning_off_64", "tuning_off_69"),
          about="tuning_off is 12-TET at A4 = 440 Hz again"),
]


def get_result_recording_map() -> dict[str, list[str]]:
    return recording_map(CHECKS)


def run_tuning_suite(adapter: TransportAdapter, calibration: dict, test_filter: set[str] | None = None) -> list[dict]:
    """Run the checks of the tuning (all, or those named in `test_filter`)."""
    return run_checks(adapter, calibration, CHECKS, test_filter=test_filter, prepare=prepare)
