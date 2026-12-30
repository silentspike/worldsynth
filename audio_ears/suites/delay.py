"""The delay: where its repeats lie, how loud they are, and that they die away.

A short burst goes in; the recording holds the burst and its repeats, and
each repeat is found as a copy of the burst (analyzers/objective/echoes.py).
What a control promises is what is measured: a time in milliseconds is a
place in samples, a feedback of 0.4 is 7.96 dB from repeat to repeat.

Until 2026-11-25 the four tests of this suite could not fail on any of this:
a tail that lasted longer than 0.1 s was a 10, whatever time and feedback
were set (audit of the effect suites, B3).

Every check names the place in src/dsp/effects/delay.zig its value comes from.
"""
from __future__ import annotations


import numpy as np

from ..analyzers.objective.echoes import (
    burst_start, find_repeats, level_db, one_pole_lowpass_db, round_gain_db,
)
from ..core.checks import UR22, Check, Rig, Takes, recording_map, run_checks
from ..core.reading import Reading, at_most, near
from ..core.transport import TransportAdapter

WHERE = "src/dsp/effects/delay.zig"

# ParamIDs (src/engine/param.zig).
OSC_WAVE, OSC_PAN, FILTER_BYPASS = 10, 14, 28
ENV_ATTACK, ENV_DECAY, ENV_SUSTAIN, ENV_RELEASE = 40, 41, 42, 43
MIX, TIME_L, FEEDBACK, TIME_R, LINK, MODE, SYNC = 65, 66, 67, 84, 85, 86, 87
LOWPASS, HIGHPASS, CHARACTER, DIFFUSION, FREEZE, NOTE_DIV, TEMPO = 96, 97, 98, 101, 104, 108, 126

WAVE_SINE, WAVE_SAW = 0, 1
MODE_STEREO, MODE_PING_PONG = 0, 1
CHARACTERS = {"clean": 0, "tape": 1, "bbd": 2, "lofi": 3}
DIV_EIGHTH, DIV_DOTTED_EIGHTH = 3, 5

BURST_AT_S = 0.4
BURST_S = 0.05
C4, C7 = 60, 96


def prepare(rig: Rig) -> None:
    """A burst of a few milliseconds into a delay at half mix, nothing else in the way."""
    rig.set(OSC_WAVE, WAVE_SAW)
    rig.set(FILTER_BYPASS, 1)
    rig.set(ENV_ATTACK, 0.001)
    rig.set(ENV_DECAY, 0.05)
    rig.set(ENV_SUSTAIN, 1.0)
    rig.set(ENV_RELEASE, 0.005)
    # Dry and wet at the same weight: a repeat at the level of the burst
    # reads 0 dB. The filters of the loop out of it (above 16 kHz and below
    # 80 Hz they are not there at all).
    rig.set(MIX, 0.5)
    rig.set(LOWPASS, 20000)
    rig.set(HIGHPASS, 20)
    # What an earlier check left in the lines plays out once and is gone.
    rig.set(FEEDBACK, 0.0)
    rig.settle(0.6)


def burst(rig: Rig, started: float, note: int = C4) -> None:
    rig.at(started, BURST_AT_S)
    rig.press(note, 100, BURST_S)


def settle_time(rig: Rig) -> None:
    """A time that was set glides to its place at half a sample a sample at most; wait it out."""
    rig.settle(1.5)


def _in_samples(takes: Takes, internal: float, ur22: float) -> float:
    return takes.limit(internal, ur22)


# ── 1: where a repeat lies ──────────────────────────────────────────────

def play_time(rig: Rig) -> None:
    rig.set(LINK, 0)
    rig.set(TIME_L, 375.0)
    rig.set(TIME_R, 250.0)
    settle_time(rig)
    rig.record("delay_time", 1.4, during=lambda started: burst(rig, started), from_onset=True)


def judge_time(takes: Takes) -> list[Reading]:
    left, right, sr = takes.stereo("delay_time")
    readings = []
    for side, signal, ms in (("left", left, 375.0), ("right", right, 250.0)):
        repeat = find_repeats(signal, sr, ms / 1000.0, 1)[0]
        readings.append(near(f"{side} repeat ({ms:g} ms set)", repeat["delay_samples"], ms / 1000.0 * sr,
                             nine=_in_samples(takes, 0.5, 1.0), ten=_in_samples(takes, 0.1, 0.3), unit="samples",
                             where=f"{WHERE} (set_time_l_ms / set_time_r_ms, read_back)",
                             hint="a time in ms becomes samples with the engine's own rate"))
        readings.append(near(f"{side} repeat against the burst", repeat["gain_db"], 0.0,
                             nine=takes.limit(0.1, 0.3), ten=takes.limit(0.02, 0.1), unit="dB",
                             where=f"{WHERE} (process_stereo, the mix at its end)",
                             hint="at mix 0.5 dry and wet weigh the same"))
    return readings


# ── 2: how much quieter each repeat is ──────────────────────────────────

FEEDBACKS = (0.4, 0.8)


def play_feedback(rig: Rig) -> None:
    rig.set(TIME_L, 200.0)
    settle_time(rig)
    for fb in FEEDBACKS:
        rig.set(FEEDBACK, 0.0)
        rig.settle(0.4)
        rig.set(FEEDBACK, fb)
        rig.settle(0.3)
        rig.record(f"delay_fb_{int(fb * 100)}", 2.0, during=lambda started: burst(rig, started), from_onset=True)


def judge_feedback(takes: Takes) -> list[Reading]:
    readings = []
    for fb in FEEDBACKS:
        mono, sr = takes.mono(f"delay_fb_{int(fb * 100)}")
        repeats = find_repeats(mono, sr, 0.2, 6)
        readings.append(near(f"feedback {fb:g}: from repeat to repeat", round_gain_db(repeats, 1, 6),
                             20.0 * np.log10(fb), nine=takes.limit(0.1, 0.2), ten=takes.limit(0.02, 0.05), unit="dB",
                             where=f"{WHERE} (routing_for: back)",
                             hint="clean, with the loop's filters out, a round costs the feedback and nothing else"))
    return readings


# ── 3: the time from the tempo ──────────────────────────────────────────

SYNCED = (("120_eighth", 120.0, DIV_EIGHTH, 0.5), ("137_dotted", 137.0, DIV_DOTTED_EIGHTH, 0.75))


def play_sync(rig: Rig) -> None:
    rig.set(SYNC, 1)
    for name, bpm, division, _beats in SYNCED:
        rig.set(TEMPO, bpm)
        rig.set(NOTE_DIV, division)
        settle_time(rig)
        rig.record(f"delay_sync_{name}", 1.4, during=lambda started: burst(rig, started), from_onset=True)


def judge_sync(takes: Takes) -> list[Reading]:
    readings = []
    for name, bpm, _division, beats in SYNCED:
        mono, sr = takes.mono(f"delay_sync_{name}")
        wanted_s = 60.0 / bpm * beats
        repeat = find_repeats(mono, sr, wanted_s, 1)[0]
        readings.append(near(f"{beats:g} beats at {bpm:g} BPM", repeat["delay_samples"], wanted_s * sr,
                             nine=_in_samples(takes, 0.5, 1.0), ten=_in_samples(takes, 0.1, 0.3), unit="samples",
                             where=f"{WHERE} (process_stereo: sync_samples; NoteDivision.factor)",
                             hint="60 / bpm * beats * rate"))
    return readings


# ── 4: every character dies away ────────────────────────────────────────

CHARACTER_FEEDBACK = 0.4


def play_characters(rig: Rig) -> None:
    rig.set(OSC_WAVE, WAVE_SINE)
    rig.set(TIME_L, 200.0)
    settle_time(rig)
    for name, value in CHARACTERS.items():
        rig.set(FEEDBACK, 0.0)
        rig.set(CHARACTER, value)
        rig.settle(0.6)
        rig.set(FEEDBACK, CHARACTER_FEEDBACK)
        rig.settle(0.3)
        rig.record(f"delay_char_{name}", 2.2, during=lambda started: burst(rig, started), from_onset=True)


def judge_characters(takes: Takes) -> list[Reading]:
    set_db = 20.0 * np.log10(CHARACTER_FEEDBACK)
    readings = []
    for name in CHARACTERS:
        mono, sr = takes.mono(f"delay_char_{name}")
        repeats = find_repeats(mono, sr, 0.2, 7)
        # From the second repeat on: the first has not been through the loop.
        readings.append(at_most(f"{name}: from repeat to repeat (feedback {CHARACTER_FEEDBACK:g} is {set_db:.2f} dB)",
                                round_gain_db(repeats, 2, 7), nine=set_db + 0.5, ten=set_db + 0.1, unit="dB",
                                where=f"{WHERE} (process_feedback: the character's stage)",
                                hint="a character may take level away in the loop, never add to what the feedback sets"))
    return readings


# ── 5: the low-pass of the loop ─────────────────────────────────────────

LOOP_LOWPASS_HZ = 2000.0
LOOP_FEEDBACK = 0.8


def play_lowpass(rig: Rig) -> None:
    rig.set(OSC_WAVE, WAVE_SINE)
    rig.set(TIME_L, 200.0)
    rig.set(LOWPASS, LOOP_LOWPASS_HZ)
    settle_time(rig)
    rig.set(FEEDBACK, LOOP_FEEDBACK)
    rig.settle(0.3)
    rig.record("delay_lowpass", 2.0, during=lambda started: burst(rig, started, note=C7), from_onset=True)


def judge_lowpass(takes: Takes) -> list[Reading]:
    mono, sr = takes.mono("delay_lowpass")
    tone_hz = 440.0 * 2.0 ** ((C7 - 69) / 12.0)
    wanted = 20.0 * np.log10(LOOP_FEEDBACK) + one_pole_lowpass_db(tone_hz, LOOP_LOWPASS_HZ, sr)
    repeats = find_repeats(mono, sr, 0.2, 5)
    return [near(f"{tone_hz:.0f} Hz through a loop low-pass at {LOOP_LOWPASS_HZ:g} Hz: from repeat to repeat",
                 round_gain_db(repeats, 1, 5), wanted, nine=takes.limit(0.2, 0.3), ten=takes.limit(0.05, 0.1), unit="dB",
                 where=f"{WHERE} (set_filter_lp, process_feedback: LP filter)",
                 hint="one pole, a = 1 - exp(-2 pi fc / rate), once a round")]


# ── 6: ping-pong ────────────────────────────────────────────────────────

PING_FEEDBACK = 0.6


def play_ping_pong(rig: Rig) -> None:
    rig.set(MODE, MODE_PING_PONG)
    rig.set(TIME_L, 200.0)
    settle_time(rig)
    rig.set(FEEDBACK, PING_FEEDBACK)
    rig.settle(0.3)
    rig.record("delay_ping_pong", 1.6, during=lambda started: burst(rig, started), from_onset=True)


def judge_ping_pong(takes: Takes) -> list[Reading]:
    left, right, sr = takes.stereo("delay_ping_pong")
    # The right side is held against a burst on the left: what the path itself does to one side more is not the delay's.
    loop_db = takes.right_over_left_db()
    right = right * 10.0 ** (-loop_db / 20.0)
    taken_off = f", the loop's {loop_db:+.2f} dB taken off" if takes.path == UR22 else ""
    onset = burst_start(left, sr)
    length = int(0.06 * sr)
    template = left[onset:onset + length]
    fb_db = 20.0 * np.log10(PING_FEEDBACK)
    first = find_repeats(left, sr, 0.2, 1, template=template, onset=onset, expected_s=[0.2])[0]
    second = find_repeats(right, sr, 0.2, 1, template=template, onset=onset, expected_s=[0.4])[0]
    third = find_repeats(left, sr, 0.2, 1, template=template, onset=onset, expected_s=[0.6])[0]
    at_first = slice(onset + int(0.2 * sr), onset + int(0.2 * sr) + length)
    other_side = level_db(right[at_first]) - level_db(left[at_first])
    tight, loose = takes.limit(0.1, 0.3), takes.limit(0.02, 0.1)
    where = f"{WHERE} (routing_for: ping_pong)"
    return [
        near("first repeat, left, against the burst", first["gain_db"], 0.0, nine=tight, ten=loose, unit="dB", where=where),
        near(f"second repeat, right{taken_off}", second["gain_db"], fb_db, nine=tight, ten=loose, unit="dB", where=where),
        near("third repeat, left", third["gain_db"], 2.0 * fb_db, nine=tight, ten=loose, unit="dB", where=where),
        at_most("right while the first repeat sounds left", other_side,
                nine=takes.limit(-80.0, -50.0), ten=takes.limit(-100.0, -60.0), unit="dB", where=where,
                hint="each repeat on one side only"),
    ]


# ── 7: frozen, the loop keeps its level ─────────────────────────────────

FREEZE_ROUND_S = 1.0


def play_freeze(rig: Rig) -> None:
    # A round of a second: the freeze is switched in the middle of it, with
    # time to spare for a hand that turns the control through the UI.
    rig.set(TIME_L, FREEZE_ROUND_S * 1000.0)
    settle_time(rig)
    rig.set(FEEDBACK, 0.4)
    rig.settle(0.3)

    def freeze_after_burst(started: float) -> None:
        burst(rig, started)
        rig.at(started, BURST_AT_S + 0.3)
        rig.set(FREEZE, 1)

    try:
        rig.record("delay_freeze", 9.5, during=freeze_after_burst, from_onset=True)
    finally:
        rig.set(FREEZE, 0)


def judge_freeze(takes: Takes) -> list[Reading]:
    mono, sr = takes.mono("delay_freeze")
    onset = burst_start(mono, sr)
    round_n = int(FREEZE_ROUND_S * sr)
    # Whole rounds of the loop, so each window holds the same.
    dry = mono[onset:onset + round_n]
    early = mono[onset + 2 * round_n:onset + 3 * round_n]
    late = mono[onset + 7 * round_n:onset + 8 * round_n]
    return [
        near("the frozen loop after five rounds more", level_db(late) - level_db(early), 0.0,
             nine=takes.limit(0.1, 0.2), ten=takes.limit(0.02, 0.05), unit="dB",
             where=f"{WHERE} (routing_for: freeze; process_stereo: glide_time rounds the time while frozen)",
             hint="frozen, the feedback is 1 and the lines are read a whole number of samples back"),
        near("the frozen loop against the burst that went in", level_db(early) - level_db(dry), 0.0,
             nine=takes.limit(0.5, 0.7), ten=takes.limit(0.1, 0.2), unit="dB",
             where=f"{WHERE} (aim_routing, Routing.approach)",
             hint="what is in the line when it freezes stays at its level: the input fades out as the feedback comes up"),
    ]


# ── 8: the diffusion keeps left and right apart ─────────────────────────

def play_diffusion(rig: Rig) -> None:
    rig.set(OSC_PAN, -1.0)
    rig.set(DIFFUSION, 1.0)
    rig.set(TIME_L, 200.0)
    settle_time(rig)
    rig.record("delay_diffusion", 1.2, during=lambda started: burst(rig, started), from_onset=True)


def judge_diffusion(takes: Takes) -> list[Reading]:
    left, right, sr = takes.stereo("delay_diffusion")
    onset = burst_start(left, sr)
    dry = slice(onset, onset + int(0.06 * sr))
    wet = slice(onset + int(0.2 * sr), onset + int(0.45 * sr))
    return [
        # The control: with the source hard left, the right is silent to begin with.
        at_most("right against left while the dry burst sounds (the source is hard left)",
                level_db(right[dry]) - level_db(left[dry]), nine=takes.limit(-80.0, -50.0),
                ten=takes.limit(-100.0, -60.0), unit="dB", where="src/engine/engine.zig (oscillator pan)"),
        at_most("right against left while the diffused repeat sounds",
                level_db(right[wet]) - level_db(left[wet]), nine=takes.limit(-60.0, -45.0),
                ten=takes.limit(-80.0, -55.0), unit="dB", where=f"{WHERE} (apply_diffusion)",
                hint="left and right go through the same four all-passes one after the other, with one position between them"),
    ]


CHECKS = [
    Check("1-EchoTime", "hard", play_time, judge_time, ("delay_time",),
          about="375 ms left and 250 ms right are 18000 and 12000 samples"),
    Check("2-Feedback", "hard", play_feedback, judge_feedback, tuple(f"delay_fb_{int(fb * 100)}" for fb in FEEDBACKS),
          about="each repeat is the feedback quieter than the one before"),
    Check("3-TempoSync", "quality", play_sync, judge_sync, tuple(f"delay_sync_{name}" for name, *_ in SYNCED),
          about="the time follows tempo and note value"),
    Check("4-CharactersDecay", "quality", play_characters, judge_characters,
          tuple(f"delay_char_{name}" for name in CHARACTERS),
          about="clean, tape, BBD and lo-fi all die away at least as fast as the feedback says"),
    Check("5-LoopLowpass", "quality", play_lowpass, judge_lowpass, ("delay_lowpass",),
          about="the low-pass of the loop takes what a one-pole takes, once a round"),
    Check("6-PingPong", "quality", play_ping_pong, judge_ping_pong, ("delay_ping_pong",),
          about="left, right, left, each the feedback quieter"),
    Check("7-Freeze", "quality", play_freeze, judge_freeze, ("delay_freeze",),
          about="the frozen loop neither fades nor grows"),
    Check("8-DiffusionSides", "quality", play_diffusion, judge_diffusion, ("delay_diffusion",),
          about="a repeat on the left stays on the left when it is diffused"),
]


def get_result_recording_map() -> dict[str, list[str]]:
    return recording_map(CHECKS)


def run_delay_suite(adapter: TransportAdapter, calibration: dict, test_filter: set[str] | None = None) -> list[dict]:
    """Run the checks of the delay (all, or those named in `test_filter`)."""
    return run_checks(adapter, calibration, CHECKS, test_filter=test_filter, prepare=prepare)
