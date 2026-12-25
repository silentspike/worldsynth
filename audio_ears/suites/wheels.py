"""Pitch wheel, modulation wheel and a pitch that moves, on the running engine.

  Bend-Up            the wheel at its top bends by its range, to the cent
  Bend-Octave-Down   with a range of twelve semitones, the wheel at its bottom is an octave down
  Bend-Glide         a wheel that jumps arrives as a glide: no period differs from the last by a step
  Vibrato-Clean      a vibrato from the matrix leaves nothing at the block rate beside the tone
  Vibrato-Wavetable  the same on the wavetable, FM, the sub and the formant voice: each takes
  Vibrato-FM         the pitch of the note on a way of its own, and each took it once per
  Vibrato-Sub        block when the oscillators had stopped doing so
  Vibrato-Formant
  ModWheel-Level     the modulation wheel is a source of the matrix: routed to the level, it takes it down
  Frame-By-Matrix    the matrix moves the frame position of the wavetable: a macro carries it to the saw
  Sustain-Holds      with the pedal down a key let go sounds on; the pedal up lets it ring out
  Controllers-Reset  reset all controllers (CC 121) lifts the pedal: a held note rings out

Until WP-497 the engine threw MIDI pitch bend away, the wheels of the UI
wrote into the phase modes of two oscillators, the pitch of a voice was set
once per block (a vibrato carried sidebands 50 dB beside a partial at 2 kHz)
and reached oscillator 1 only, and the frame position was no target.
"""
import json
import threading
import time
from dataclasses import dataclass

import numpy as np

from ..core import take_events
from ..core.capture import WAV_DIR, get_run_id, load_capture, record_raw
from ..core.transport import TransportAdapter
from ..core.reading import TARGET
from . import wt_morph

_RECORDING_MAP: dict[str, list[str]] = {}

SINE, FM, WAVETABLE, FORMANT = 0, 6, 7, 12
NOTE, HIGH_NOTE = 72, 96
PARAM_BEND_RANGE, PARAM_FRAME, PARAM_MACRO_1 = 216, 173, 250
MATRIX_SLOT_0 = 220  # source, target, amount
SOURCE_LFO_1, SOURCE_MACRO_1, SOURCE_MOD_WHEEL = 0, 6, 14
TARGET_PITCH, TARGET_LEVEL, TARGET_FRAME = 2, 3, 5
RECORDINGS = {
    "Bend-Up": "wheel_bend_up",
    "Bend-Octave-Down": "wheel_bend_octave_down",
    "Bend-Glide": "wheel_bend_glide",
    "Vibrato-Clean": "wheel_vibrato",
    "Vibrato-Wavetable": "wheel_vibrato_wavetable",
    "Vibrato-FM": "wheel_vibrato_fm",
    "Vibrato-Sub": "wheel_vibrato_sub",
    "Vibrato-Formant": "wheel_vibrato_formant",
    "ModWheel-Level": "wheel_mod_level",
    "Frame-By-Matrix": "wheel_frame_by_matrix",
    "Sustain-Holds": "wheel_sustain_holds",
    "Controllers-Reset": "wheel_controllers_reset",
}
CC_SUSTAIN, CC_RESET_ALL = 64, 121
# The sustain tests: the key is let go at MOVE_AT_S, the pedal lifted (or
# the controllers reset) LIFT_AFTER_S later; the release is short.
LIFT_AFTER_S = 0.6
KEY_LET_GO = ("Sustain-Holds", "Controllers-Reset")
ATTACK_S = 0.005
SHORT_RELEASE_S = 0.05
# Each recording: silence, the note, and the wheel (or control) moved about
# MOVE_AT_S after its onset. Every time is read from the onset, and counted in
# the frames of the engine: under load it computes less than the clock of the
# sender goes on (a note of 1.6 s came as 1.41 s of sound, without a gap), and
# a recording begins late. By that clock the wheel moved up to 0.29 s too
# early, and a bend of 1200 cents read as 987.
LEAD_S = 0.5
MOVE_AT_S = 1.0
RECORD_S = 2.4  # from the onset on: the last command is sent at 1.6 s and may come 0.3 s later
STEP_S = 0.01    # the onset and the end of a note are read to this
LEAST_READ_S = 0.1  # a level or a pitch is read over this at least
# Nobody holds this key down. The engine notes where each note off lands in a
# recording, of any key, but not where a controller does: one of this key goes
# out before what is moved and one behind it, on the same connection.
MARK_KEY = 0


@dataclass(frozen=True)
class Came:
    """Where the engine had what was sent, in seconds of its sound from the note on: what was moved (the wheel, the
    pedal) lies between `least_s` and `most_s`; `key_s` is the key let go, if it was while the note was recorded.
    `clock_s` is `least_s` by the clock of the suite: what the engine is short of it, it did not compute in that time."""
    least_s: float
    most_s: float
    key_s: float | None = None
    clock_s: float | None = None

    @property
    def behind_ms(self) -> float:
        return 0.0 if self.clock_s is None else 1000.0 * (self.clock_s - self.least_s)


CAME: dict[str, Came] = {}


def came_of(events: dict | None, note: int, clock_s: float | None = None) -> Came | None:
    """From the events the engine wrote beside a recording (core/take_events.py); None where they do not say it."""
    if not events or events.get("dropped"):
        return None
    sr = float(events["sample_rate"])
    at = lambda kind, key: [e["frame"] / sr for e in events["events"] if (e["kind"], e["note"]) == (kind, key)]
    on, off, marks = at("note_on", note), at("note_off", note), at("note_off", MARK_KEY)
    if len(on) != 1 or len(marks) != 2 or len(off) > 1:
        return None
    return Came(marks[0] - on[0], marks[1] - on[0], off[0] - on[0] if off else None, clock_s)


def get_result_recording_map() -> dict[str, list[str]]:
    return dict(_RECORDING_MAP)


def note_hz(note: int) -> float:
    return 440.0 * 2.0 ** ((note - 69) / 12.0)


# ── measurements ─────────────────────────────────────────────────────

def crossings(signal: np.ndarray) -> np.ndarray:
    """Upward zero crossings, each placed between two samples."""
    signal = np.asarray(signal, dtype=np.float64)
    at = np.nonzero((signal[:-1] <= 0.0) & (signal[1:] > 0.0))[0]
    return at + (-signal[at]) / (signal[at + 1] - signal[at])


def pitch_hz(signal: np.ndarray, sr: int, start_s: float, end_s: float) -> float:
    marks = crossings(signal[int(start_s * sr): int(end_s * sr)])
    if len(marks) < 3:
        return 0.0
    return float((len(marks) - 1) * sr / (marks[-1] - marks[0]))


def cents(from_hz: float, to_hz: float) -> float:
    if from_hz <= 0.0 or to_hz <= 0.0:
        return float("nan")
    return float(1200.0 * np.log2(to_hz / from_hz))


def rms(signal: np.ndarray, sr: int, start_s: float, end_s: float) -> float:
    piece = np.asarray(signal[int(start_s * sr): int(end_s * sr)], dtype=np.float64)
    return float(np.sqrt(np.mean(piece ** 2))) if len(piece) else 0.0


def band_limited(signal: np.ndarray, sr: int, hz: float) -> np.ndarray:
    """The tone alone, a third of an octave either way: what is left of noise does not move its crossings."""
    from scipy.signal import butter, sosfiltfilt
    sos = butter(4, [hz * 2.0 ** (-1.0 / 3.0), hz * 2.0 ** (4.0 / 12.0)], btype="bandpass", fs=sr, output="sos")
    return sosfiltfilt(sos, np.asarray(signal, dtype=np.float64))


def block_rate_sidebands_db(signal: np.ndarray, sr: int, tone_hz: float, block_hz: float) -> float:
    """Energy 100 Hz either side of tone + and - the block rate, against the tone and its own motion (150 Hz either side)."""
    piece = np.asarray(signal, dtype=np.float64)
    piece = piece[: sr] * np.hanning(min(len(piece), sr)) if len(piece) >= sr else piece * np.hanning(len(piece))
    spectrum = np.abs(np.fft.rfft(piece)) ** 2
    hz = np.fft.rfftfreq(len(piece), 1.0 / sr)

    def band(centre: float, width: float) -> float:
        return float(spectrum[(hz >= centre - width) & (hz <= centre + width)].sum())

    tone = band(tone_hz, 150.0)
    if tone <= 0.0:
        return 0.0
    return float(10.0 * np.log10(max(band(tone_hz - block_hz, 100.0) + band(tone_hz + block_hz, 100.0), 1e-30) / tone))


# In samples: what cannot take its pitch at each sample takes it every 16 (src/engine/block_engines.zig). Coarser steps
# lie nearest to the tone at a rate of their own, which neither the block's nor that of 16 reads.
PITCH_STEPS = (16, 32, 64)
VIBRATO_REACH = 0.04  # a partial moves by 3 % either way at 50 cents, and its own lines go on a little


def step_rate_sidebands_db(signal: np.ndarray, sr: int, tone_hz: float, step_hz: float) -> float:
    """Energy 100 Hz either side of the tone + and - every multiple of the step rate, against the tone and its own motion.

    A place where a partial of the tone moves itself is left out: it cannot be told from a step there.
    """
    piece = np.asarray(signal, dtype=np.float64)[:sr]
    spectrum = np.abs(np.fft.rfft(piece * np.hanning(len(piece)))) ** 2
    hz = np.fft.rfftfreq(len(piece), 1.0 / sr)
    tone = float(spectrum[np.abs(hz - tone_hz) <= 150.0].sum())
    if tone <= 0.0:
        return 0.0
    places = [abs(tone_hz + way * times * step_hz) for times in range(1, int(sr / 2 / step_hz) + 1) for way in (-1, 1)]
    beside = 0.0
    for place in places:
        partial = max(1, round(place / tone_hz)) * tone_hz
        if place < sr / 2 - 100.0 and abs(place - partial) > VIBRATO_REACH * partial + 200.0:
            beside += float(spectrum[np.abs(hz - place) <= 100.0].sum())
    return float(10.0 * np.log10(max(beside, 1e-30) / tone))


def score_cents(off: float) -> int:
    return 10 if off <= 1.0 else 9 if off <= 2.0 else 8 if off <= 4.0 else 5 if off <= 15.0 else 0


def judge_one(name: str, signal: np.ndarray, sr: int, block_hz: float) -> dict:
    """One test on its note, `signal` beginning with the onset."""
    result = {"name": name, "gate": "quality"}
    if not name.startswith("Vibrato-"):
        if (came := CAME.get(name)) is None:
            return {**result, "objective_score": 0, "passed": False, "detail": "NOT MEASURED: where the commands landed in the recording is not known"}
        if (came.key_s is None) == (name in KEY_LET_GO):
            return {**result, "objective_score": 0, "passed": False,
                    "detail": f"NOT MEASURED: the engine had {'no' if came.key_s is None else 'a'} note off of the key in the recording"}
        settled = (came.most_s + 0.3, RECORD_S - 0.1)
        at_rest = (0.2, (came.least_s if came.key_s is None else came.key_s) - 0.1)
        held = settled if came.key_s is None else (came.key_s + 0.2, came.least_s - 0.1)
        if min(end - start for start, end in (at_rest, held, settled)) < LEAST_READ_S:
            return {**result, "objective_score": 0, "passed": False,
                    "detail": f"NOT MEASURED: the commands came {at_rest[1] + 0.1:.2f} to {came.most_s:.2f} s after the onset, too near to it, to each other or to the end"}
    if name in ("Bend-Up", "Bend-Octave-Down"):
        expected = 200.0 if name == "Bend-Up" else -1200.0
        tone = note_hz(NOTE)
        rest = pitch_hz(band_limited(signal, sr, tone), sr, *at_rest)
        bent_hz = tone * 2.0 ** (expected / 1200.0)
        bent = pitch_hz(band_limited(signal, sr, bent_hz), sr, *settled)
        moved = cents(rest, bent)
        off = abs(moved - expected) if moved == moved else 1e9
        score = score_cents(off)
        return {**result, "objective_score": score, "passed": score >= TARGET, "bend_cents": moved,
                "detail": f"the wheel bends by {moved:.2f} cents ({expected:.0f} asked), from {rest:.2f} Hz"}
    if name == "Bend-Glide":
        # The wheel jumps to its top: 200 cents. Every period against the one before it.
        marks = crossings(signal[int((came.least_s - 0.2) * sr): int((came.most_s + 0.5) * sr)])
        if len(marks) < 20:
            return {**result, "objective_score": 0, "passed": False, "detail": "no tone"}
        track = 1200.0 * np.log2((sr / np.diff(marks)) / note_hz(NOTE))
        largest = float(np.abs(np.diff(track)).max())
        arrived = float(np.median(track[-20:]))
        # A jump lies inside one period and shows as two changes that add up
        # to 200 cents: the larger is 100 at least. Gliding in 5 ms, a period
        # of 1.9 ms sees at most 200 * (1 - exp(-1.9 / 5)) = 63 cents.
        score = 0 if arrived < 190.0 else 10 if largest <= 70.0 else 9 if largest <= 80.0 else 8 if largest <= 90.0 else 4
        return {**result, "objective_score": score, "passed": score >= TARGET, "largest_step_cents": largest,
                "detail": f"a jump of the wheel by 200 cents arrives at {arrived:.1f} cents; no period differs from the one before by more than {largest:.1f} cents"}
    if name.startswith("Vibrato-"):
        # The sub sounds an octave under its key and is played an octave higher.
        tone = note_hz(HIGH_NOTE)
        piece = signal[int(0.3 * sr):]
        beside = block_rate_sidebands_db(piece, sr, tone, block_hz)
        steps, step = max((step_rate_sidebands_db(piece, sr, tone, sr / size), size) for size in PITCH_STEPS)
        worst = max(beside, steps)
        windowed = np.asarray(piece[: sr], dtype=np.float64) * np.hanning(min(len(piece), sr))
        spectrum = np.abs(np.fft.rfft(windowed)) ** 2
        hz = np.fft.rfftfreq(len(windowed), 1.0 / sr)
        still = float(spectrum[np.abs(hz - tone) <= 10.0].sum() / max(spectrum[np.abs(hz - tone) <= 150.0].sum(), 1e-30))
        # That the pitch moves: less than half of the tone stays within 10 Hz of the note.
        score = 0 if still >= 0.5 else 10 if worst <= -80.0 else 9 if worst <= -75.0 else 8 if worst <= -70.0 else 5 if worst <= -60.0 else 0
        return {**result, "objective_score": score, "passed": score >= TARGET, "sidebands_db": beside, "step_sidebands_db": steps,
                "detail": f"vibrato of 6 Hz on {tone:.0f} Hz ({still:.2f} of the tone stays within 10 Hz): {beside:.1f} dB at the block rate ({block_hz:.1f} Hz) beside it, "
                          f"{steps:.1f} dB at the rate of steps of {step} samples ({sr / step:.0f} Hz) and its multiples, the worst of {', '.join(map(str, PITCH_STEPS))}"}
    if name == "ModWheel-Level":
        before, after = rms(signal, sr, *at_rest), rms(signal, sr, *settled)
        ratio = after / before if before > 0.0 else 0.0
        # With an amount of -0.8 the matrix takes the level of the voice from 1 to 0.2 with the wheel at its top.
        off = abs(ratio - 0.2)
        score = 10 if off <= 0.01 else 9 if off <= 0.02 else 8 if off <= 0.04 else 5 if off <= 0.1 else 0
        return {**result, "objective_score": score, "passed": score >= TARGET, "level_ratio": ratio,
                "detail": f"the wheel at its top takes the level to {ratio:.3f} of what it was (0.200 asked)"}
    if name == "Frame-By-Matrix":
        keys = wt_morph.key_frames()
        tone = wt_morph.note_hz(wt_morph.NOTE)
        sizes = wt_morph.partials_at(signal, sr, settled[0], settled[1], tone, wt_morph.PARTIALS)
        level = float(np.sqrt(np.sum(sizes ** 2)))
        if level <= 1e-6:
            return {**result, "objective_score": 0, "passed": False, "detail": "no tone"}
        saw = np.abs(keys[1][: wt_morph.PARTIALS + 1])
        sine = np.abs(keys[0][: wt_morph.PARTIALS + 1])
        off_saw = float(np.abs(sizes / level - saw / np.sqrt(np.sum(saw ** 2))).max())
        off_sine = float(np.abs(sizes / level - sine / np.sqrt(np.sum(sine ** 2))).max())
        score = wt_morph.spectrum_score(off_saw)
        return {**result, "objective_score": score, "passed": score >= TARGET, "spectrum_off": off_saw,
                "detail": f"a macro at a third, routed to the frame position: the partials are {100 * off_saw:.1f} % of the level off the saw (and {100 * off_sine:.0f} % off the sine it started from)"}
    if name == "Sustain-Holds":
        return judge_sustain(result, signal, sr, block_hz, came, "the pedal is lifted")
    if name == "Controllers-Reset":
        return judge_sustain(result, signal, sr, block_hz, came, "reset all controllers")
    return {**result, "objective_score": 0, "passed": False, "detail": "unknown test"}


def steps_of(signal: np.ndarray, sr: int) -> np.ndarray:
    """The level of every STEP_S."""
    size = int(STEP_S * sr)
    return np.sqrt(np.mean(np.square(signal[: len(signal) // size * size].reshape(-1, size)), axis=1))


def from_onset(signal: np.ndarray, sr: int) -> tuple[np.ndarray | None, str]:
    """RECORD_S of the recording from the onset of its note on, or why there is none."""
    level = steps_of(signal, sr)
    if (top := float(np.max(level, initial=0.0))) <= 1e-6:
        return None, "no tone"
    onset = int(np.argmax(level > 0.5 * top)) * int(STEP_S * sr)
    if onset == 0:
        return None, "NOT MEASURED: the note was there before the recording, its onset is missing"
    if onset + int(RECORD_S * sr) > len(signal):
        return None, f"NOT MEASURED: the note began {onset / sr:.2f} s into the recording, its end is missing"
    return signal[onset: onset + int(RECORD_S * sr)], ""


def judge_sustain(result: dict, signal: np.ndarray, sr: int, block_hz: float, came: Came, lifted_by: str) -> dict:
    """The note while the key is down, after it is let go with the pedal down, after the pedal is lifted."""
    down = rms(signal, sr, 0.2, came.key_s - 0.1)
    if down <= 1e-6:
        return {**result, "objective_score": 0, "passed": False, "detail": "no tone"}
    held = rms(signal, sr, came.key_s + 0.2, came.least_s - 0.1) / down
    gone = rms(signal, sr, came.most_s + 0.3, RECORD_S) / down
    # A command takes effect within the block it lands in; the half level comes within the attack and goes within the release.
    sounded = float(np.flatnonzero(steps_of(signal, sr) > 0.5 * down)[-1] + 1) * STEP_S
    slack = 1.0 / block_hz + STEP_S
    as_long = came.least_s - ATTACK_S - slack <= sounded <= came.most_s + SHORT_RELEASE_S + slack
    off = abs(held - 1.0)
    if held < 0.5:
        score, why = 0, "the note ended with the key: the pedal did not hold it"
    elif gone > 0.1:
        score, why = 0, f"the note sounds on after {lifted_by}"
    elif not as_long:
        score, why = 0, f"the note sounded {sounded:.2f} s, the commands asked for {came.least_s:.2f} to {came.most_s:.2f} s"
    else:
        score = 10 if off <= 0.02 and gone <= 0.003 else 9 if off <= 0.05 and gone <= 0.01 else 8 if off <= 0.1 and gone <= 0.03 else 5
        why = (f"held at {held:.3f} of its level with the key up; {20 * np.log10(max(gone, 1e-9)):.1f} dB after {lifted_by}; "
               f"sounded {sounded:.2f} s, asked for {came.least_s:.3f} to {came.most_s:.3f} s")
    return {**result, "objective_score": score, "passed": score >= TARGET, "held_ratio": held, "after_ratio": gone, "detail": why}


def judge(load, block_hz: float) -> list[dict]:
    results = []
    for name, recording in RECORDINGS.items():
        loaded = load(recording)
        if loaded is None:
            results.append({"name": name, "gate": "quality", "objective_score": 0, "passed": False, "detail": "no recording"})
            continue
        left, right, sr = loaded
        note, why = from_onset(0.5 * (np.asarray(left, dtype=np.float64) + np.asarray(right, dtype=np.float64)), sr)
        if note is None:
            results.append({"name": name, "gate": "quality", "objective_score": 0, "passed": False, "detail": why})
            continue
        behind = {"engine_behind_clock_ms": round(CAME[name].behind_ms, 1)} if name in CAME else {}
        results.append({**judge_one(name, note, sr, block_hz), **behind})
    return results


_BLOCK_HZ = {"value": 375.0}


def score_ur22_semantic(results: list[dict], calibration: dict) -> None:
    """Judge the loopback recordings by the same measurements as the captures; the lower score stands."""
    from ..core.capture import load_ur22_segment

    def load(name: str):
        return load_ur22_segment(name, calibration=calibration)

    by_name = {result.get("name"): result for result in results}
    for judged in judge(load, _BLOCK_HZ["value"]):
        result = by_name.get(judged["name"])
        if result is None:
            continue
        verify = result.get("ur22_verify_score")
        score = float(judged["objective_score"])
        if verify is not None:
            score = min(score, float(verify))
        result["ur22_score"] = round(score, 1)
        result["ur22_detail"] = judged["detail"]
        result["ur22_semantic"] = True


def run_wheels_suite(adapter: TransportAdapter, calibration: dict) -> list[dict]:
    """Run the tests of the wheels and of the moving pitch."""
    fixture = adapter.fixture
    ws_send = adapter.ws_send
    _RECORDING_MAP.clear()
    _RECORDING_MAP.update({name: [recording] for name, recording in RECORDINGS.items()})
    captures: dict[str, tuple] = {}

    def sp(param_id, value):
        adapter.set_param(param_id, value)

    def wheel(command: str, value: float):
        ws_send(json.dumps({"cmd": command, "val": value}))

    def control(number: int, value: int):
        ws_send(json.dumps({"cmd": "control_change", "cc": number, "val": value}))

    def slot(source: int, target: int, amount: float):
        sp(MATRIX_SLOT_0, source)
        sp(MATRIX_SLOT_0 + 1, target)
        sp(MATRIX_SLOT_0 + 2, amount)

    def marked(what) -> None:
        """Do it between two marks, which the engine notes in the recording."""
        mark = json.dumps({"cmd": "note_off", "id": MARK_KEY})
        ws_send(mark)
        what()
        ws_send(mark)

    def record(name: str, note: int, move=None, lift=None) -> None:
        """Play a note into the recording and call `move` MOVE_AT_S after it, or let the key go there and call `lift` LIFT_AFTER_S later."""
        box: dict = {}
        CAME.pop(name, None)
        adapter.flush_ui()
        recorder = threading.Thread(target=lambda: box.update(path=record_raw(ws_send, RECORDINGS[name], LEAD_S + RECORD_S + 0.3)))
        recorder.start()
        time.sleep(LEAD_S)
        begun = time.monotonic()
        adapter.note_on(note, 100)
        time.sleep(MOVE_AT_S)
        if lift is not None:
            adapter.note_off(note)
            time.sleep(LIFT_AFTER_S)
        clock_s = time.monotonic() - begun
        marked(move or lift or (lambda: None))
        recorder.join()
        if lift is None:
            adapter.note_off(note)
        time.sleep(0.3)
        captures[RECORDINGS[name]] = load_capture(box["path"])
        try:
            events = take_events.fetch(get_run_id(RECORDINGS[name]), WAV_DIR, RECORDINGS[name])
        except take_events.TakeTimingError as missing:
            events = None
            print(f"    {missing}")
        if came := came_of(events, note, clock_s):
            CAME[name] = came
            print(f"    {RECORDINGS[name]}: {came.least_s:.3f} s of sound from the note to the command, {clock_s:.3f} s by the clock: "
                  f"the engine {came.behind_ms:+.0f} ms behind it")
        else:
            print(f"    {RECORDINGS[name]}: where its commands landed is not known")

    def plain_sine():
        adapter.reset()
        sp(fixture.get("osc_engine", 10), SINE)
        sp(fixture.get("osc_level", 13), 1.0)
        sp(28, 1.0)  # filter_bypass
        sp(fixture.get("env_attack", 40), ATTACK_S)
        sp(fixture.get("env_sustain", 42), 1.0)
        sp(fixture.get("master_volume", 5), 0.5)
        wheel("pitch_bend", 0.0)
        wheel("mod_wheel", 0.0)
        time.sleep(0.1)

    total = len(RECORDINGS)
    print(f"\n  [1/{total}] Bend-Up...")
    plain_sine()
    sp(PARAM_BEND_RANGE, 2.0)
    record("Bend-Up", NOTE, lambda: wheel("pitch_bend", 1.0))
    wheel("pitch_bend", 0.0)

    print(f"\n  [2/{total}] Bend-Octave-Down...")
    sp(PARAM_BEND_RANGE, 12.0)
    time.sleep(0.1)
    record("Bend-Octave-Down", NOTE, lambda: wheel("pitch_bend", -1.0))
    wheel("pitch_bend", 0.0)
    sp(PARAM_BEND_RANGE, 2.0)

    print(f"\n  [3/{total}] Bend-Glide...")
    time.sleep(0.1)
    record("Bend-Glide", NOTE, lambda: wheel("pitch_bend", 1.0))
    wheel("pitch_bend", 0.0)

    print(f"\n  [4/{total}] Vibrato-Clean...")
    plain_sine()
    sp(51, 6.0)  # lfo_rate
    sp(52, 1.0)  # lfo_depth
    slot(SOURCE_LFO_1, TARGET_PITCH, 0.25)
    time.sleep(0.1)
    record("Vibrato-Clean", HIGH_NOTE)
    for number, (name, engine) in enumerate((("Vibrato-Wavetable", WAVETABLE), ("Vibrato-FM", FM), ("Vibrato-Formant", FORMANT),
                                             ("Vibrato-Sub", SINE)), start=5):
        print(f"\n  [{number}/{total}] {name}...")
        sp(fixture.get("osc_engine", 10), engine)
        sub = name == "Vibrato-Sub"
        if sub:
            sp(fixture.get("osc_level", 13), 0.0)
            sp("sub_level", 1.0)
        time.sleep(0.1)
        record(name, HIGH_NOTE + 12 if sub else HIGH_NOTE)
    sp("sub_level", 0.0)
    slot(0, 0, 0.0)
    sp(52, 0.0)

    print(f"\n  [9/{total}] ModWheel-Level...")
    plain_sine()
    slot(SOURCE_MOD_WHEEL, TARGET_LEVEL, -0.8)
    time.sleep(0.1)
    record("ModWheel-Level", NOTE, lambda: wheel("mod_wheel", 1.0))
    wheel("mod_wheel", 0.0)
    slot(0, 0, 0.0)

    print(f"\n  [10/{total}] Frame-By-Matrix...")
    adapter.reset()
    sp(fixture.get("osc_engine", 10), WAVETABLE)
    sp(fixture.get("osc_level", 13), 1.0)
    sp(28, 1.0)
    sp(fixture.get("env_attack", 40), ATTACK_S)
    sp(fixture.get("env_sustain", 42), 1.0)
    sp(fixture.get("master_volume", 5), 0.5)
    sp(PARAM_FRAME, 0.0)
    sp(PARAM_MACRO_1, 0.0)
    slot(SOURCE_MACRO_1, TARGET_FRAME, 1.0)
    time.sleep(0.1)
    record("Frame-By-Matrix", wt_morph.NOTE, lambda: sp(PARAM_MACRO_1, 1.0 / 3.0))
    sp(PARAM_MACRO_1, 0.0)
    slot(0, 0, 0.0)

    print(f"\n  [11/{total}] Sustain-Holds...")
    plain_sine()
    sp(fixture.get("env_release", 43), SHORT_RELEASE_S)
    control(CC_SUSTAIN, 127)
    time.sleep(0.05)
    record("Sustain-Holds", NOTE, lift=lambda: control(CC_SUSTAIN, 0))
    control(CC_SUSTAIN, 0)

    print(f"\n  [12/{total}] Controllers-Reset...")
    plain_sine()
    sp(fixture.get("env_release", 43), SHORT_RELEASE_S)
    control(CC_SUSTAIN, 127)
    time.sleep(0.05)
    record("Controllers-Reset", NOTE, lift=lambda: control(CC_RESET_ALL, 0))
    control(CC_SUSTAIN, 0)
    adapter.reset()

    # The block rate of the running engine: its period at the capture rate.
    first = next(iter(captures.values()))
    sr = first[2]
    period = int(fixture.get("engine_period", 128))
    _BLOCK_HZ["value"] = sr / period

    results = judge(lambda recording: captures.get(recording), _BLOCK_HZ["value"])
    for result in results:
        print(f"    {result['name']:<18} {result['objective_score']:>4}  {result['detail']}")
    passed = sum(1 for result in results if result["passed"])
    print(f"\n  ═══ WHEELS: {passed}/{len(results)} passed ═══")
    return results
