"""Formant effect test suite — the vowel the effect lays over the sound is the vowel of the table.

  Vowel-A … Vowel-U   a low saw through each vowel in full: the response is the five bells
  Voice-Bass/-Soprano the same for the two ends of the voice control
  Sharp-Wide/-Narrow  the formants twice and half as wide
  Mix-Half            half the mix is half the gains in dB
  Vowel-Jump          the vowel set from A to U and back at once under a held note
  Mix-Jump            the mix set to zero and back at once under a held note

The effect (src/dsp/effects/formant.zig) is five bells in series whose poles
are the formants of a sung vowel. What it should do to any frequency follows
from the table, the four controls and the sample rate (`response_db`, the
formulas of the engine written a second time, the gains solved here again);
no number in this suite comes from a run.

The response is measured with a saw at 55 Hz: each of its harmonics is one
point of the response, the level of the harmonic through the effect against
its level without it, next to the formula at that frequency. A hundred
points from 55 Hz to 5.5 kHz, each good to a few hundredths of a dB; the
largest distance from the formula scores. (Noise was tried first: in a
narrow band at 250 Hz three seconds of it are good to 2 dB only.)

For the controls that move, a sine is held on the first formant of A and
the measure is the energy further than 400 Hz from it against all of it. A
formant that moves changes the level of the tone, which is the effect and
stays near the tone; a control that steps adds energy everywhere. The
controls are set in three jumps and not turned in many small steps: over a
slow link the steps of a ride arrive in bursts, and what was measured
changed by 10 dB from one run to the next. What gliding bells leave after
such jumps is known from a model of them (JUMP_IDEAL_DB); within 7 dB of
that is the full score.

Every quantity is measured twice: on the capture of the engine and on what
came back through the UR22 loopback (`score_ur22_semantic`).
"""
import math
import threading
import time

import numpy as np

from ..core.capture import record_raw, load_capture
from ..core import reference_take
from ..core.transport import TransportAdapter
from ..core.reading import TARGET
from .chorus_flanger_phaser import _note_hz, _steady
from .fx_distortion import TOP_HZ, LINE_HZ, _spectrum
from .fx_mix import between_harmonics_db

_RECORDING_MAP: dict[str, list[str]] = {}

SINE = 0
SAW = 1
MASTER_VOLUME = 5
VOWEL, MIX, VOICE, SHARP = 80, 81, 213, 214
VOLUME = 0.12      # the strongest formant stands 14 dB over the plain sound: stay under the output stage
KNEE = 0.90
PROBE = 33         # A1, 55 Hz: a saw whose harmonics sample the response every 55 Hz
PROBE_TOP_HZ = 5500.0
HELD = 76          # E5, 659 Hz: a sine on the first formant of A
# Energy far from the held tone that bells with gliding controls leave after the jumps, in dB (test_formant_suite.py).
JUMP_IDEAL_DB = {"Vowel-Jump": -84.0, "Mix-Jump": -88.0}
# The jumps: (share of the recording, value).
VOWEL_JUMPS = ((0.25, 1.0), (0.5, 0.0), (0.75, 1.0))
MIX_JUMPS = ((0.25, 0.0), (0.5, 1.0), (0.75, 0.0))

FLOOR_DB = 24.0
TURN_DOWN = 0.4
# Formant values of the Csound manual: frequency in Hz, level in dB, bandwidth in Hz.
VOICES = {
    "bass": [((600, 1040, 2250, 2450, 2750), (0, -7, -9, -9, -20), (60, 70, 110, 120, 130)),
             ((400, 1620, 2400, 2800, 3100), (0, -12, -9, -12, -18), (40, 80, 100, 120, 120)),
             ((250, 1750, 2600, 3050, 3340), (0, -30, -16, -22, -28), (60, 90, 100, 120, 120)),
             ((400, 750, 2400, 2600, 2900), (0, -11, -21, -20, -40), (40, 80, 100, 120, 120)),
             ((350, 600, 2400, 2675, 2950), (0, -20, -32, -28, -36), (40, 80, 100, 120, 120))],
    "tenor": [((650, 1080, 2650, 2900, 3250), (0, -6, -7, -8, -22), (80, 90, 120, 130, 140)),
              ((400, 1700, 2600, 3200, 3580), (0, -14, -12, -14, -20), (70, 80, 100, 120, 120)),
              ((290, 1870, 2800, 3250, 3540), (0, -15, -18, -20, -30), (40, 90, 100, 120, 120)),
              ((400, 800, 2600, 2800, 3000), (0, -10, -12, -12, -26), (40, 80, 100, 120, 120)),
              ((350, 600, 2700, 2900, 3300), (0, -20, -17, -14, -26), (40, 60, 100, 120, 120))],
    "countertenor": [((660, 1120, 2750, 3000, 3350), (0, -6, -23, -24, -38), (80, 90, 120, 130, 140)),
                     ((440, 1800, 2700, 3000, 3300), (0, -14, -18, -20, -20), (70, 80, 100, 120, 120)),
                     ((270, 1850, 2900, 3350, 3590), (0, -24, -24, -36, -36), (40, 90, 100, 120, 120)),
                     ((430, 820, 2700, 3000, 3300), (0, -10, -26, -22, -34), (40, 80, 100, 120, 120)),
                     ((370, 630, 2750, 3000, 3400), (0, -20, -23, -30, -34), (40, 60, 100, 120, 120))],
    "alto": [((800, 1150, 2800, 3500, 4950), (0, -4, -20, -36, -60), (80, 90, 120, 130, 140)),
             ((400, 1600, 2700, 3300, 4950), (0, -24, -30, -35, -60), (60, 80, 120, 150, 200)),
             ((350, 1700, 2700, 3700, 4950), (0, -20, -30, -36, -60), (50, 100, 120, 150, 200)),
             ((450, 800, 2830, 3500, 4950), (0, -9, -16, -28, -55), (70, 80, 100, 130, 135)),
             ((325, 700, 2530, 3500, 4950), (0, -12, -30, -40, -64), (50, 60, 170, 180, 200))],
    "soprano": [((800, 1150, 2900, 3900, 4950), (0, -6, -32, -20, -50), (80, 90, 120, 130, 140)),
                ((350, 2000, 2800, 3600, 4950), (0, -20, -15, -40, -56), (60, 100, 120, 150, 200)),
                ((270, 2140, 2950, 3900, 4950), (0, -12, -26, -26, -44), (60, 90, 100, 120, 120)),
                ((450, 800, 2830, 3800, 4950), (0, -11, -22, -22, -50), (70, 80, 100, 130, 135)),
                ((325, 700, 2700, 3800, 4950), (0, -16, -35, -40, -60), (50, 60, 170, 180, 200))],
}
VOICE_ORDER = ("bass", "tenor", "countertenor", "alto", "soprano")
HOME_VOICE = 1


def _bell_power(freq, peak, width, gain):
    u = (freq / peak) ** 2
    damp = (width / peak) ** 2
    gap = (1.0 - u) ** 2
    return (gap + gain * gain * damp * u) / (gap + damp * u)


def solve_gains(freqs, levels, widths, rounds: int = 60) -> list[float]:
    """Gains in dB for which the level at every formant is the table's, as far as gains of 0 dB and more allow."""
    wanted = [max(0.0, FLOOR_DB + level) for level in levels]
    gains = list(wanted)
    for _ in range(rounds):
        got = [sum(10.0 * math.log10(_bell_power(at, f, w, 10.0 ** (g / 20.0))) for f, w, g in zip(freqs, widths, gains)) for at in freqs]
        gains = [max(0.0, g + 0.7 * (want - have)) for g, want, have in zip(gains, wanted, got)]
    return gains


_SOLVED = {voice: [solve_gains(*vowel) for vowel in VOICES[voice]] for voice in VOICE_ORDER}


def shape_at(vowel: float, voice: float, sharp: float, depth: float):
    """The five formants (frequency, bandwidth, gain in dB) and the level of the whole in dB."""
    place = min(max(vowel, 0.0), 1.0) * 4.0
    lower = int(min(3, math.floor(place)))
    way = place - lower
    v = min(max(voice, -1.0), 1.0)
    among = HOME_VOICE * (1.0 + v) if v < 0.0 else HOME_VOICE + (4 - HOME_VOICE) * v
    under = int(min(3, math.floor(among)))
    up = among - under

    def between(pick, log: bool):
        def at(voice_index, vowel_index, b):
            value = pick(voice_index, vowel_index)[b]
            return math.log(value) if log else value
        out = []
        for b in range(5):
            low = at(under, lower, b) + way * (at(under, lower + 1, b) - at(under, lower, b))
            high = at(under + 1, lower, b) + way * (at(under + 1, lower + 1, b) - at(under + 1, lower, b))
            value = low + up * (high - low)
            out.append(math.exp(value) if log else value)
        return out

    hz = between(lambda a, b: VOICES[VOICE_ORDER[a]][b][0], True)
    width = [w * 2.0 ** (-min(max(sharp, -1.0), 1.0)) for w in between(lambda a, b: VOICES[VOICE_ORDER[a]][b][2], True)]
    deep = min(max(depth, 0.0), 1.0)
    gain = [deep * g for g in between(lambda a, b: _SOLVED[VOICE_ORDER[a]][b], False)]
    return hz, width, gain, -TURN_DOWN * FLOOR_DB * deep


def response_db(freq, sr: int, vowel: float, voice: float = 0.0, sharp: float = 0.0, depth: float = 1.0):
    """What the effect does at `freq` (Hz, array or number), in dB: the filters the engine runs."""
    hz, width, gain, level = shape_at(vowel, voice, sharp, depth)
    freq = np.asarray(freq, dtype=np.float64)
    total = np.full(freq.shape, level)
    for peak, bw, gain_db in zip(hz, width, gain):
        peak = min(peak, 0.45 * sr - bw / 2)
        g = math.tan(math.pi * peak / sr)
        k = (math.tan(math.pi * (peak + bw / 2) / sr) - math.tan(math.pi * (peak - bw / 2) / sr)) / g
        s = np.tan(np.pi * freq / sr) / g
        gap = (1.0 - s * s) ** 2
        total = total + 10.0 * np.log10((gap + (s * k * 10.0 ** (gain_db / 20.0)) ** 2) / (gap + (s * k) ** 2))
    return total


# name, (vowel, voice, sharp, mix)
SETTINGS = [
    ("Vowel-A", (0.0, 0.0, 0.0, 1.0)), ("Vowel-E", (0.25, 0.0, 0.0, 1.0)), ("Vowel-I", (0.5, 0.0, 0.0, 1.0)),
    ("Vowel-O", (0.75, 0.0, 0.0, 1.0)), ("Vowel-U", (1.0, 0.0, 0.0, 1.0)),
    ("Voice-Bass", (0.0, -1.0, 0.0, 1.0)), ("Voice-Soprano", (0.0, 1.0, 0.0, 1.0)),
    ("Sharp-Wide", (0.25, 0.0, -1.0, 1.0)), ("Sharp-Narrow", (0.25, 0.0, 1.0, 1.0)),
    ("Mix-Half", (0.0, 0.0, 0.0, 0.5)),
]
RECORDINGS: dict[str, list[str]] = {name: ["fmt_dry", f"fmt_{name.lower().replace('-', '_')}"] for name, _ in SETTINGS}
RECORDINGS["Vowel-Jump"] = ["fmt_held_steady", "fmt_held_far", "fmt_held_vowel"]
RECORDINGS["Mix-Jump"] = ["fmt_held_steady", "fmt_held_off", "fmt_held_mix"]

def get_result_recording_map() -> dict[str, list[str]]:
    return dict(_RECORDING_MAP)


def harmonic_levels(signal: np.ndarray, sr: int, f0: float, top_hz: float = PROBE_TOP_HZ):
    """Level in dB of every harmonic of `f0` up to `top_hz`: (frequencies, dB)."""
    spectrum, freqs = _spectrum(signal, sr)
    harmonics = f0 * np.arange(1, int(top_hz / f0) + 1)
    levels = [10.0 * np.log10(spectrum[np.abs(freqs - hz) <= LINE_HZ].sum() + 1e-30) for hz in harmonics]
    return harmonics, np.array(levels)


def _judge(load, close_db: float = 0.3, floor_db: float = 70.0) -> list[dict]:
    """Measure and score all tests on one path.

    `load(name)` returns (left, right, sample_rate) or None. `close_db` is
    how near to the formula the response has to be for the full score;
    harmonics more than `floor_db` under the strongest one of the plain saw
    are not counted (on the loopback they lie in its noise).
    """
    judged: list[dict] = []

    def mono(name: str):
        recording = load(name)
        if recording is None:
            return None
        left, right, sr = recording
        return _steady(left, sr) + _steady(right, sr), sr

    f0 = _note_hz(PROBE)
    dry = mono("fmt_dry")
    for name, setting in SETTINGS:
        wet = mono(f"fmt_{name.lower().replace('-', '_')}")
        if dry is None or wet is None:
            continue
        harmonics, wet_db = harmonic_levels(wet[0], wet[1], f0)
        _, dry_db = harmonic_levels(dry[0], dry[1], f0)
        counted = dry_db >= dry_db.max() - floor_db
        measured = (wet_db - dry_db)[counted]
        at = harmonics[counted]
        should = response_db(at, wet[1], *setting)
        off = measured - should
        worst = int(np.argmax(np.abs(off)))
        highest = int(np.argmax(should))
        error = float(abs(off[worst]))
        score = 10 if error <= close_db else 9 if error <= 2 * close_db else 8 if error <= 3.5 * close_db else 6 if error <= 3.0 else 3
        judged.append({
            "name": name, "objective_score": score, "passed": score >= TARGET, "gate": "quality",
            "detail": f"{len(at)} harmonics: largest distance from the bells {off[worst]:+.2f}dB at {at[worst]:.0f}Hz; strongest "
                      f"{at[highest]:.0f}Hz {measured[highest]:+.2f}dB (should be {should[highest]:+.2f})",
            "error_db": error, "peak_hz": float(at[highest]), "peak_db": float(measured[highest]), "points": int(len(at)),
        })

    hz = _note_hz(HELD)
    steady = mono("fmt_held_steady")
    # The measure is against the level of the tone, and the tone is at its
    # quietest where the ride takes the formant away from it: the noise of
    # a path counts by the recording with the control held there.
    for name, recording, quiet_name in (("Vowel-Jump", "fmt_held_vowel", "fmt_held_far"), ("Mix-Jump", "fmt_held_mix", "fmt_held_off")):
        moved, quiet = mono(recording), mono(quiet_name)
        if steady is None or moved is None or quiet is None:
            continue
        steady_db = max(between_harmonics_db(steady[0], steady[1], hz, top_hz=TOP_HZ),
                        between_harmonics_db(quiet[0], quiet[1], hz, top_hz=TOP_HZ))
        blind = reference_take.blind([steady, quiet], moved, hz, steady_db)
        if blind:
            judged.append(reference_take.not_judged(name, blind))
            continue
        moved_db = between_harmonics_db(moved[0], moved[1], hz, top_hz=TOP_HZ)
        ideal = max(JUMP_IDEAL_DB[name], steady_db)
        score = 10 if moved_db <= ideal + 7.0 else 8 if moved_db <= ideal + 12.0 else 6 if moved_db <= ideal + 20.0 else 3
        judged.append({
            "name": name, "objective_score": score, "passed": score >= TARGET, "gate": "quality",
            "detail": f"far from the tone {moved_db:.1f}dB (control at rest, where the tone is quietest, {steady_db:.1f}dB; gliding bells {JUMP_IDEAL_DB[name]:.0f}dB)",
            "between_db": moved_db, "between_steady_db": steady_db,
        })
    return judged


def score_ur22_semantic(results: list[dict], calibration: dict) -> None:
    """Judge the loopback recordings by the same measurements as the captures.

    The response is a ratio of two recordings, so the gain and the response
    of the loopback cancel. Its noise lies 45 dB under the strongest
    harmonic of the plain saw at this level: harmonics further down are not
    counted there, and on the formula means within 0.5 dB. The lower of the
    two scores stands.
    """
    from ..core.capture import load_ur22_segment

    by_name = {result.get("name"): result for result in results}
    for judged in _judge(lambda name: load_ur22_segment(name, calibration=calibration), close_db=0.5, floor_db=40.0):
        result = by_name.get(judged["name"])
        if result is None:
            continue
        verify = result.get("ur22_verify_score")
        score = float(judged["objective_score"])
        if verify is not None:
            score = min(score, float(verify))
        result["ur22_score"] = round(score, 1)
        result["ur22_detail"] = judged["detail"] + (
            f" | capture match {float(verify):.1f}" if verify is not None else "")
        result["ur22_semantic"] = True


def run_formant_suite(adapter: TransportAdapter, calibration: dict) -> list[dict]:
    """Run the tests of the formant effect."""
    fixture = adapter.fixture
    ws_send = adapter.ws_send
    _RECORDING_MAP.clear()
    _RECORDING_MAP.update(RECORDINGS)
    captures: dict[str, tuple] = {}

    def sp(param_id, value):
        adapter.set_param(param_id, value)

    def flush():
        flush_ui = getattr(adapter, "flush_ui", None)
        if callable(flush_ui):
            flush_ui()
        time.sleep(0.05)

    def setting(vowel, voice, sharp, mix):
        sp(VOWEL, vowel)
        sp(VOICE, voice)
        sp(SHARP, sharp)
        sp(MIX, mix)

    def record(name: str, note: int, duration_s: float = 3.0, during=None):
        flush()
        adapter.note_on(note, 100)
        time.sleep(0.6)
        box: dict = {}
        thread = threading.Thread(target=lambda: box.update(path=record_raw(ws_send, name, duration_s)))
        started = time.time()
        thread.start()
        if during is not None:
            during(started, duration_s)
        thread.join()
        adapter.note_off(note)
        time.sleep(0.5)
        captures[name] = load_capture(box["path"])
        left, right, sr = captures[name]
        highest = float(max(np.abs(left).max(), np.abs(right).max()))
        if highest > KNEE:
            raise RuntimeError(f"{name} peaks at {highest:.2f}: over the knee of the output stage, not a test of the formants")

    adapter.reset()
    sp(fixture.get("osc_engine", 10), SAW)
    sp(fixture.get("osc_level", 13), 1.0)
    sp(28, 1.0)  # filter_bypass: the plain oscillator
    sp(MASTER_VOLUME, VOLUME)
    setting(0.0, 0.0, 0.0, 0.0)

    print(f"\n  [1/3] A saw at {_note_hz(PROBE):.0f} Hz without the effect, then through each setting...")
    record("fmt_dry", PROBE)
    for name, values in SETTINGS:
        setting(*values)
        record(f"fmt_{name.lower().replace('-', '_')}", PROBE)

    print(f"\n  [2/3] A sine at {_note_hz(HELD):.0f} Hz with the vowel at rest, then set from A to U and back...")
    sp(fixture.get("osc_engine", 10), SINE)
    setting(0.0, 0.0, 0.0, 1.0)
    record("fmt_held_steady", HELD, 4.0)
    setting(1.0, 0.0, 0.0, 1.0)
    record("fmt_held_far", HELD, 3.0)
    setting(0.0, 0.0, 0.0, 0.0)
    record("fmt_held_off", HELD, 3.0)
    setting(0.0, 0.0, 0.0, 1.0)

    def jumps(param_id, plan):
        def during(started: float, duration_s: float):
            for share, value in plan:
                wait = started + share * duration_s - time.time()
                if wait > 0:
                    time.sleep(wait)
                sp(param_id, value)
        return during

    record("fmt_held_vowel", HELD, 4.0, during=jumps(VOWEL, VOWEL_JUMPS))

    print("\n  [3/3] ...and with the mix set to zero and back...")
    setting(0.0, 0.0, 0.0, 1.0)
    record("fmt_held_mix", HELD, 4.0, during=jumps(MIX, MIX_JUMPS))

    setting(0.0, 0.0, 0.0, 0.0)
    sp(MASTER_VOLUME, 1.0)
    sp(28, 0.0)
    flush()

    results = _judge(captures.get)
    for result in results:
        print(f"    {result['name']:<14} {result['objective_score']:>4.1f}  {result['detail']}")
    total = sum(r["objective_score"] for r in results)
    print(f"\n  Formant Suite: {total:.1f}/{len(RECORDINGS) * 10}")
    return results
