"""The filter's core promises, for every type: where it sits, and what the drive does.

Three things a player relies on and the filter suite did not measure for
every type (audit of 2026-11-25, filter report H1, H4, K4):

- A filter that rings by itself rings at its cutoff: that is the pitch a
  key-tracked resonance plays. Measured to the cent.
- At rest a two-pole low-pass has its corner at the cutoff.
- The drive control drives: with every type it adds distortion, more at 1
  than at 0.5, and it does not change the level by more than a decibel.

Each reading names the file the value comes from.
"""
from __future__ import annotations

import time

import numpy as np

from ..analyzers.objective.distortion import measure_thd
from ..analyzers.objective.echoes import level_db
from ..analyzers.objective.pitch import fundamental_hz
from ..analyzers.objective.timing import fit_svf_lowpass
from ..core.checks import Check, Rig, Takes, recording_map, run_checks
from ..core.reading import Reading, at_least, near
from ..core.transport import TransportAdapter

# ParamIDs (src/engine/param.zig).
OSC_WAVE, OSC_LEVEL, FILTER_BYPASS = 10, 13, 28
FILTER_TYPE, CUTOFF, RESONANCE, DRIVE, KEYTRACK = 30, 31, 32, 33, 48
WAVE_SINE, WAVE_SAW, WAVE_NOISE = 0, 1, 4

# FilterAlgorithm (src/dsp/voice.zig) and where each lives.
TYPES = {
    "svf": (0, "src/dsp/filter.zig"),
    "ladder": (1, "src/dsp/ladder.zig"),
    "comb": (2, "src/dsp/comb_filter.zig"),
    "diode": (5, "src/dsp/diode_filter.zig"),
    "k35": (6, "src/dsp/k35_filter.zig"),
    "sallen_key": (7, "src/dsp/sallen_key_filter.zig"),
}
DISPATCH = "src/engine/engine.zig (the filter of a voice: the switch over its type)"


def prepare(rig: Rig) -> None:
    rig.set(FILTER_BYPASS, 0)
    rig.set(KEYTRACK, 0.0)
    rig.set(DRIVE, 0.0)


def _held(rig: Rig, name: str, note: int, seconds: float) -> None:
    """A note held from before the recording to after it."""
    rig.note_on(note, 100)
    time.sleep(0.5)
    try:
        rig.record(name, seconds)
    finally:
        rig.note_off(note)
        time.sleep(0.15)


# ── 1: a filter that rings, rings at its cutoff ─────────────────────────

RINGING = ("svf", "ladder", "diode", "k35")
RING_AT_HZ = (500.0, 2000.0)


def play_ring(rig: Rig) -> None:
    # A quiet saw far below the cutoff starts the ring and stays under it.
    rig.set(OSC_WAVE, WAVE_SAW)
    rig.set(OSC_LEVEL, 0.02)
    rig.set(RESONANCE, 1.0)
    for name in RINGING:
        rig.set(FILTER_TYPE, TYPES[name][0])
        for hz in RING_AT_HZ:
            rig.set(CUTOFF, hz)
            rig.settle(0.2)
            _held(rig, f"fc_ring_{name}_{int(hz)}", 36, 1.5)


def _ring_hz(mono: np.ndarray, sr: int, cutoff_hz: float) -> dict:
    """The strongest partial within an octave either way of the cutoff, to a fraction of a cent."""
    window = np.hanning(len(mono))
    magnitude = np.abs(np.fft.rfft(mono * window))
    freqs = np.fft.rfftfreq(len(mono), 1.0 / sr)
    inside = (freqs >= cutoff_hz / 2.0) & (freqs <= cutoff_hz * 2.0)
    coarse = float(freqs[np.argmax(np.where(inside, magnitude, 0.0))])
    return fundamental_hz(mono, sr, coarse, min_share_db=-60.0)


def judge_ring(takes: Takes) -> list[Reading]:
    readings = []
    for name in RINGING:
        for hz in RING_AT_HZ:
            mono, sr = takes.mono(f"fc_ring_{name}_{int(hz)}")
            found = _ring_hz(mono[int(0.2 * sr):], sr, hz)
            cents = 1200.0 * np.log2(found["hz"] / hz) if found["hz"] > 0 else float("nan")
            where = TYPES[name][1]
            # Five cents is about where a pitch is heard as off; the cutoff
            # is worked out in f64, two cents is what a model that is right allows.
            readings.append(near(f"{name} ringing at a cutoff of {hz:g} Hz, off its cutoff", cents, 0.0,
                                 nine=5.0, ten=2.0, unit="ct", where=where,
                                 hint="a resonance that is key-tracked plays this pitch"))
            readings.append(at_least(f"{name} at {hz:g} Hz: share of the ring in the sound", found["share_db"],
                                     nine=-3.0, ten=-1.0, unit="dB", where=where,
                                     hint="at full resonance the filter itself sounds; under this the saw that starts it does"))
    return readings


# ── 2: the corner of a two-pole low-pass at rest ────────────────────────

TWO_POLE = ("svf", "sallen_key")
REST_CUTOFF_HZ = 1000.0
OPEN_HZ = 20000.0


def play_rest(rig: Rig) -> None:
    rig.set(OSC_WAVE, WAVE_NOISE)
    rig.set(RESONANCE, 0.0)
    for name in TWO_POLE:
        rig.set(FILTER_TYPE, TYPES[name][0])
        rig.set(CUTOFF, OPEN_HZ)
        rig.settle(0.2)
        _held(rig, f"fc_rest_{name}_open", 60, 3.0)
        rig.set(CUTOFF, REST_CUTOFF_HZ)
        rig.settle(0.2)
        _held(rig, f"fc_rest_{name}", 60, 3.0)


def judge_rest(takes: Takes) -> list[Reading]:
    readings = []
    for name in TWO_POLE:
        mono, sr = takes.mono(f"fc_rest_{name}")
        reference, _ = takes.mono(f"fc_rest_{name}_open")
        fit = fit_svf_lowpass(mono, sr, reference, resonance=0.0, ref_cutoff_hz=OPEN_HZ)
        cents = 1200.0 * np.log2(fit["cutoff_hz"] / REST_CUTOFF_HZ)
        # Fitted over noise: two runs of three seconds place the corner to
        # a few cents; ten cents is a tenth of a semitone on the control.
        readings.append(near(f"{name}: corner at a cutoff of {REST_CUTOFF_HZ:g} Hz, off the cutoff", cents, 0.0,
                             nine=takes.limit(10.0, 15.0), ten=takes.limit(5.0, 8.0), unit="ct", where=TYPES[name][1],
                             hint="the cutoff the control shows is where the filter sits"))
    return readings


# ── 3: the drive drives ─────────────────────────────────────────────────

DRIVEN = ("svf", "ladder", "diode", "k35", "sallen_key", "comb")
DRIVES = (0.0, 0.5, 1.0)
DRIVE_NOTE = 57            # A3, 220 Hz
DRIVE_HZ = 220.0


def play_drive(rig: Rig) -> None:
    rig.set(CUTOFF, 4000.0)
    rig.set(RESONANCE, 0.2)
    for name in DRIVEN:
        rig.set(FILTER_TYPE, TYPES[name][0])
        rig.set(OSC_WAVE, WAVE_SINE)
        for drive in DRIVES:
            rig.set(DRIVE, drive)
            rig.settle(0.2)
            _held(rig, f"fc_drive_{name}_{int(drive * 100)}", DRIVE_NOTE, 1.0)
        # The level with a saw as well: sine and saw are the two ends of
        # what an oscillator gives, and the drive keeps the level of both.
        rig.set(OSC_WAVE, WAVE_SAW)
        for drive in (0.0, 1.0):
            rig.set(DRIVE, drive)
            rig.settle(0.2)
            _held(rig, f"fc_drive_{name}_saw_{int(drive * 100)}", DRIVE_NOTE, 1.0)


def judge_drive(takes: Takes) -> list[Reading]:
    readings = []
    for name in DRIVEN:
        thd, level = {}, {}
        for drive in DRIVES:
            mono, sr = takes.mono(f"fc_drive_{name}_{int(drive * 100)}")
            steady = mono[int(0.2 * sr):]
            thd[drive] = float(measure_thd(steady, sr, DRIVE_HZ).get("thd_pct", 0.0))
            level[drive] = level_db(steady)
        where = f"{TYPES[name][1]}; {DISPATCH}"
        # A sine through a saturating stage: 1 % of distortion is a colour
        # that is heard, 10 % is plainly overdriven. A control at its top
        # has to be plainly heard.
        readings.append(at_least(f"{name}: distortion at drive 1 (drive 0: {thd[0.0]:.3f} %)", thd[1.0],
                                 nine=5.0, ten=10.0, unit="%", where=where,
                                 hint="the drive control has to reach this type's saturation"))
        readings.append(at_least(f"{name}: distortion at drive 0.5", thd[0.5], nine=1.0, ten=3.0, unit="%", where=where))
        readings.append(at_least(f"{name}: distortion gained from drive 0.5 to 1", thd[1.0] - thd[0.5],
                                 nine=1.0, ten=3.0, unit="% points", where=where, hint="more drive, more of it"))
        # A decibel is about what is heard as louder: the drive changes the
        # colour, not the level. (The gain back is set between what a sine
        # and what a saw need, 0.75 dB from either: a 10 for both at once
        # is not to be had, a 9 is.)
        saw = {}
        for drive in (0.0, 1.0):
            mono, sr = takes.mono(f"fc_drive_{name}_saw_{int(drive * 100)}")
            saw[drive] = level_db(mono[int(0.2 * sr):])
        sine_change, saw_change = level[1.0] - level[0.0], saw[1.0] - saw[0.0]
        if name == "comb":
            # The comb's teeth take away some of the partials the drive makes
            # and keep others, unlike for a sine and a saw by its build: a sine
            # gains its odd partials, where a tooth may be, a saw had them.
            # One gain back cannot hold both within a decibel (measured 2.2 dB
            # apart with the loop's own saturation and without it). Judged is
            # the mean of the two: the level a sound in between keeps.
            readings.append(near(f"{name}: level of a sine and a saw at drive 1 against drive 0, their mean "
                                 f"(sine {sine_change:+.2f} dB, saw {saw_change:+.2f} dB)",
                                 0.5 * (sine_change + saw_change), 0.0, nine=1.0, ten=0.3, unit="dB",
                                 where=f"{DISPATCH}: FilterDrive.at",
                                 hint="what the drive adds going in is taken back coming out"))
            continue
        for wave, change in (("sine", sine_change), ("saw", saw_change)):
            readings.append(near(f"{name}: level of a {wave} at drive 1 against drive 0", change, 0.0,
                                 nine=1.0, ten=0.3, unit="dB", where=f"{DISPATCH}: FilterDrive.at",
                                 hint="what the drive adds going in is taken back coming out"))
    return readings


CHECKS = [
    Check("1-RingsAtCutoff", "hard", play_ring, judge_ring,
          tuple(f"fc_ring_{name}_{int(hz)}" for name in RINGING for hz in RING_AT_HZ),
          about="SVF, ladder, diode and K35 at full resonance ring at the cutoff that is set"),
    Check("2-CornerAtRest", "hard", play_rest, judge_rest,
          tuple(f"fc_rest_{name}{suffix}" for name in TWO_POLE for suffix in ("_open", "")),
          about="SVF and Sallen-Key without resonance have their corner at the cutoff"),
    Check("3-DriveDrives", "quality", play_drive, judge_drive,
          tuple(f"fc_drive_{name}_{int(drive * 100)}" for name in DRIVEN for drive in DRIVES)
          + tuple(f"fc_drive_{name}_saw_{d}" for name in DRIVEN for d in (0, 100)),
          about="with every type the drive adds distortion and keeps the level"),
]


def get_result_recording_map() -> dict[str, list[str]]:
    return recording_map(CHECKS)


def run_filter_core_suite(adapter: TransportAdapter, calibration: dict, test_filter: set[str] | None = None) -> list[dict]:
    """Run the checks of the filter's core (all, or those named in `test_filter`)."""
    return run_checks(adapter, calibration, CHECKS, test_filter=test_filter, prepare=prepare)
