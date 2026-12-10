"""The pitch of the audio input (#535): a layer plays what comes in.

The engine hears a sound file (`audio_in_file`, engine/audio_in.zig) of
phrases a voice might sing or a bass play, each with harmonics and a pause
after it; layer A plays a sine with `input_play` on
(engine/input_pitch.zig, dsp/pitch_follower.zig). Held against the file:

- 1-Follow: each steady phrase (E2, A2, A3 17 cents sharp) at its pitch,
  between the keys as it was sung, as one note each, with level;
- 2-Vibrato: a phrase with a vibrato of 30 cents stays one note and swings
  as far as the input;
- 3-Gate: in the pauses the layer is silent (the note ends with the input).

Before #535 nothing played the input: every check fails there (silence).
"""
from __future__ import annotations

import json
import math
import os
import struct
import tempfile

import numpy as np

from ..analyzers.objective import courses as co
from ..core.checks import Check, Rig, Takes, recording_map, run_checks
from ..core.engine_info import engine_info
from ..core.reading import Reading, at_least, at_most, near
from ..core.transport import TransportAdapter

WHERE = "src/engine/input_pitch.zig"
FOLLOWER = "src/dsp/pitch_follower.zig"

# ParamIDs (src/engine/param.zig).
OSC_ENGINE, FILTER_BYPASS = 10, 28
ENV_ATTACK, ENV_DECAY, ENV_SUSTAIN, ENV_RELEASE = 40, 41, 42, 43
INPUT_PLAY, INPUT_GATE = 380, 381
SINE = 0

# The phrases: (name, Hz, vibrato in cents, seconds); a pause after each.
PHRASES = (
    ("E2", 82.4069, 0.0, 1.2),
    ("A2", 110.0, 0.0, 1.0),
    ("A3+17", 220.0 * 2.0 ** (17.0 / 1200.0), 0.0, 1.0),
    ("G4~", 391.995, 30.0, 1.6),
)
PAUSE_S = 0.4
VIBRATO_HZ = 5.5
AMPLITUDE = 0.25


def _send(rig: Rig, command: dict) -> None:
    rig.adapter.ws_send(json.dumps(command))


def _rate() -> int:
    info = engine_info() or {}
    return int(info.get("sample_rate") or 48000)


def _wav(path: str, samples: np.ndarray, sr: int) -> None:
    data = (np.clip(samples, -1.0, 1.0) * 32767.0).astype("<i2").tobytes()
    with open(path, "wb") as f:
        f.write(b"RIFF" + struct.pack("<I", 36 + len(data)) + b"WAVE")
        f.write(b"fmt " + struct.pack("<IHHIIHH", 16, 1, 1, sr, sr * 2, 2, 16))
        f.write(b"data" + struct.pack("<I", len(data)) + data)


def phrases_file(sr: int) -> tuple[str, float]:
    """The phrases as a WAV at the engine's rate (a voice: three harmonics, soft edges); its length."""
    parts = [np.zeros(int(PAUSE_S * sr))]
    for _, hz, vib, seconds in PHRASES:
        t = np.arange(int(seconds * sr)) / sr
        f = hz * 2.0 ** (vib / 1200.0 * np.sin(2.0 * np.pi * VIBRATO_HZ * t))
        phase = 2.0 * np.pi * np.cumsum(f) / sr
        tone = np.sin(phase) + 0.4 * np.sin(2.0 * phase) + 0.2 * np.sin(3.0 * phase)
        edge = np.minimum(1.0, np.minimum(t, seconds - t) / 0.01)
        parts += [AMPLITUDE * tone * edge, np.zeros(int(PAUSE_S * sr))]
    x = np.concatenate(parts)
    # Where the engine can read it: the suite runs on the engine's machine. TMPDIR moves it (gettempdir reads it).
    path = os.path.join(tempfile.gettempdir(), f"input_pitch_phrases_{sr}.wav")
    _wav(path, x, sr)
    return path, len(x) / sr


def prepare(rig: Rig) -> None:
    """A sine on layer A, open, quick; the input not played yet."""
    rig.set(INPUT_PLAY, 0)
    rig.set(OSC_ENGINE, SINE)
    rig.set(FILTER_BYPASS, 1)
    rig.set(ENV_ATTACK, 0.005)
    rig.set(ENV_DECAY, 0.05)
    rig.set(ENV_SUSTAIN, 1.0)
    rig.set(ENV_RELEASE, 0.03)
    rig.set(INPUT_GATE, -45.0)
    rig.settle(0.3)


def play_phrases(rig: Rig) -> None:
    path, seconds = phrases_file(_rate())
    rig.set(INPUT_PLAY, 1)
    _send(rig, {"cmd": "audio_in_file", "path": path})
    rig.settle(0.1)
    # The file plays over again: two rounds hold every phrase whole once.
    rig.record("input_pitch_phrases", 2.0 * seconds + 0.2)
    _send(rig, {"cmd": "audio_in_file", "path": "off"})
    rig.set(INPUT_PLAY, 0)
    rig.settle(0.3)


def heard_notes(takes: Takes) -> tuple[list[dict], np.ndarray, np.ndarray, np.ndarray, int]:
    x, sr = takes.mono("input_pitch_phrases")
    edges, hz = co.periods(x, sr)
    # A silent pause is one long "period" between two crossings: no note (below C1).
    notes = [n for n in co.steady_notes(edges, hz, sr, min_s=0.3, tol_ct=50.0) if n["note"] >= 24]
    return notes, x, edges, hz, sr


def _midi(hz: float) -> float:
    return 69.0 + 12.0 * math.log2(hz / 440.0)


def _found(notes: list[dict], hz: float) -> dict | None:
    key = round(_midi(hz))
    runs = [n for n in notes if n["note"] == key]
    return max(runs, key=lambda n: n["to_s"] - n["from_s"]) if runs else None


# ── 1: each steady phrase at its pitch ──────────────────────────────────

def judge_follow(takes: Takes) -> list[Reading]:
    notes, x, _, _, sr = heard_notes(takes)
    readings = []
    for name, hz, vib, seconds in PHRASES:
        if vib > 0.0:
            continue
        run = _found(notes, hz)
        if run is None:
            off = 1200.0
        else:
            # The middle of the note, past the follower's start and before its end.
            a = int((run["from_s"] + 0.15) * sr)
            b = int((run["to_s"] - 0.1) * sr)
            got = co.refined_hz(x[a:b], sr, hz, (hz * 0.8, hz * 1.25)) if b - a > sr // 10 else 0.0
            off = 1200.0 * math.log2(got / hz) if got > 0 else 1200.0
        readings.append(near(f"{name}: the layer's pitch against the input's", off, 0.0,
                             nine=takes.limit(1.0, 2.0), ten=takes.limit(0.3, 0.5), unit="ct",
                             where=f"{FOLLOWER} (analyse, refine_by_phase); {WHERE} (bend)",
                             hint="the note on the nearest key, its voice bent by the tuning expression to what was heard"))
        held = (run["to_s"] - run["from_s"]) if run else 0.0
        readings.append(at_least(f"{name}: held as one note (of {seconds:.1f} s)", held, nine=seconds - 0.25, ten=seconds - 0.15,
                                 unit="s", where=f"{FOLLOWER} (W, HOP_DEC, steady); {WHERE} (strike)",
                                 hint="the follower needs a window of the tone before it is sure; the note ends with it"))
    level = 20.0 * math.log10(max(float(np.sqrt(np.mean(x ** 2))), 1e-12))
    readings.append(at_least("the layer's level over the phrases (RMS)", level, nine=-40.0, ten=-30.0, unit="dBFS",
                             where=WHERE, hint="a silent layer plays nothing of the input"))
    return readings


# ── 2: a vibrato stays one note and swings as far ───────────────────────

def judge_vibrato(takes: Takes) -> list[Reading]:
    notes, x, edges, hz_track, sr = heard_notes(takes)
    name, hz, vib, seconds = PHRASES[-1]
    run = _found(notes, hz)
    where = f"{WHERE} (REKEY_SEMITONES, bend)"
    if run is None:
        swing, centre, pieces = 0.0, 1200.0, 0
    else:
        a, b = run["from_s"] + 0.2, run["to_s"] - 0.15
        t = edges[:-1] / sr
        inside = (t >= a) & (t <= b)
        ct = 1200.0 * np.log2(hz_track[inside] / hz)
        # The swing: half the spread between the 5th and 95th percentile of the periods' pitch.
        swing = float(np.percentile(ct, 95) - np.percentile(ct, 5)) / 2.0 if len(ct) > 20 else 0.0
        centre = float(np.median(ct)) if len(ct) else 1200.0
        pieces = sum(1 for n in notes if abs(n["note"] - round(_midi(hz))) <= 1 and n["to_s"] > run["from_s"] - 0.5 and n["from_s"] < run["to_s"] + 0.5)
    return [
        at_most(f"{name}: notes struck for one phrase with vibrato", float(pieces), nine=1.5, ten=1.0, unit="",
                where=where, hint="within three quarters of a semitone of its key a note is bent, not struck again"),
        near(f"{name}: the swing of the layer against the input's {vib:.0f} cents", swing - vib, 0.0,
             nine=takes.limit(6.0, 8.0), ten=takes.limit(3.0, 5.0), unit="ct", where=f"{FOLLOWER} (hop, median); {where}",
             hint="the follower finds a pitch every 256 samples and takes the median of three: a vibrato of 5.5 Hz passes"),
        near(f"{name}: the centre of the swing", centre, 0.0, nine=takes.limit(4.0, 6.0), ten=takes.limit(2.0, 3.0), unit="ct",
             where=where, hint="the vibrato swings around the note sung"),
    ]


# ── 3: silent in the pauses ─────────────────────────────────────────────

def judge_gate(takes: Takes) -> list[Reading]:
    notes, x, _, _, sr = heard_notes(takes)
    # The quiet between the notes: 0.15 s after each note ends to the next one's start.
    quiet = []
    for a, b in zip(notes, notes[1:]):
        lo, hi = int((a["to_s"] + 0.15) * sr), int((b["from_s"] - 0.02) * sr)
        if hi - lo > sr // 20:
            quiet.append(x[lo:hi])
    loudest = max((float(np.max(np.abs(q))) for q in quiet), default=1.0)
    return [
        at_least("pauses found between the phrases", float(len(quiet)), nine=3.0, ten=4.0, unit="",
                 where=WHERE, hint="each phrase ends with the input: the note is let go"),
        at_most("the loudest sample in the pauses", 20.0 * math.log10(max(loudest, 1e-12)), nine=-60.0, ten=-80.0, unit="dBFS",
                where=f"{WHERE} (release, gate)", hint="no note sounds where the input is silent"),
    ]


CHECKS = [
    Check("1-Follow", "hard", play_phrases, judge_follow, ("input_pitch_phrases",),
          about="each steady phrase played at its pitch, between the keys as sung, as one note"),
    Check("2-Vibrato", "quality", play_phrases, judge_vibrato, ("input_pitch_phrases",),
          about="a vibrato of 30 cents: one note, swinging as far as the input"),
    Check("3-Gate", "quality", play_phrases, judge_gate, ("input_pitch_phrases",),
          about="silent in the pauses: the note ends with the input"),
]


def get_result_recording_map() -> dict[str, list[str]]:
    return recording_map(CHECKS)


def run_input_pitch_suite(adapter: TransportAdapter, calibration: dict, test_filter: set[str] | None = None) -> list[dict]:
    """Run the checks of the input's pitch (all, or those named in `test_filter`)."""
    return run_checks(adapter, calibration, CHECKS, test_filter=test_filter, prepare=prepare)
