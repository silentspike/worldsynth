"""Arpeggiator test suite — do the held keys come out as the pattern, on its steps?

  Random       C E G held: a key by chance at every sixteenth
  Chance-50    upwards in sixteenths, each step played with a probability of a half
  Up           C E G held: one note at a time, upwards, an eighth each
  Down         the same downwards
  Up-Down      up and down without repeating the ends
  Octaves-2    over two octaves
  Rate-16th    sixteenths: the step is half as long
  Swing        the even steps longer, the odd ones shorter, two together as before
  Ratchet-3    three notes in every step, the same pitch
  Gate-Short   a note sounds for a quarter of its step
  Chance-0     at a probability of zero nothing sounds
  Off-Chord    switched off under held keys: the chord sounds

The arpeggiator runs in the engine (src/dsp/arpeggiator.zig, parameters 112
to 119). Until it was connected the UI sent its controls and nobody read
them.

What is measured: a sine per note, so which note sounds at a moment is the
frequency with the most energy among the notes the pattern can play (a
window of 20 ms every 2 ms). From that follow the order of the notes and
when each begins. A note is started at the beginning of a block of the
engine, so a step may be off by one block (2.7 ms at 128 frames and 48 kHz);
the measurement adds its own 2 ms.

Random and Chance-50 are the first notes a new engine plays, before any reset:
its chance stood at zero until the first one, the lowest key sounded alone and
no step was left out. The suite starts the engine again for them where it may
(the measuring machine); elsewhere they run after a reset and say so.

What chance may do, for 60 steps: every key at least 3 times and the key before
at least 3 times again (the engine's own sequence, in every window of 60: 6 and
8 at the least); 30 to 70 % of the steps played (0.1 % of fair draws lie
outside). A probability of 25 or 75 % is told from 50 in about four of five
recordings only: the share over thousands of steps is held in the engine's
tests.

Scores: the order is right or the test fails (0). The length of the steps
against what tempo and rate say: within 1 ms on average and no step off by
more than 5 ms scores 10, 2 ms / 8 ms scores 9, 4 ms / 12 ms scores 8.

Every quantity is measured twice: on the capture of the engine and on what
came back through the UR22 loopback (`score_ur22_semantic`).
"""
import time

import numpy as np

from ..core.capture import record_raw, load_capture
from ..core.transport import TransportAdapter
from ..core.levels import at_voice_level
from ..core.reading import TARGET

_RECORDING_MAP: dict[str, list[str]] = {}

SINE = 0
BPM = 120.0
CHORD = (60, 64, 67)
PARAM = {"mode": 112, "octaves": 113, "rate": 114, "swing": 115, "ratchet": 116, "chance": 117, "gate": 118, "on": 119}
# The step lengths the rate control chooses from, in beats (STEP_BEATS in the engine).
STEP_BEATS = (4.0, 2.0, 1.0, 0.5, 1.0 / 3.0, 0.25, 0.125)
EIGHTH, SIXTEENTH = 3, 5
UP, DOWN, UP_DOWN, RANDOM = 0, 1, 2, 3

WINDOW_S = 0.020
HOP_S = 0.002
RECORD_S = 4.0
CHANCE_RECORD_S = 8.0  # 60 sixteenths: in half as many a fair coin leaves the limits about 15 times as often
EACH_KEY_AT_LEAST = 3
REPEATS_AT_LEAST = 3
PLAYED_SHARE = (0.30, 0.70)

# name: what is set, and what has to come out
TESTS = {
    "Random": dict(set={"mode": RANDOM / 3, "rate": SIXTEENTH / 6}, order=(60, 64, 67), step=SIXTEENTH, random=True, seconds=CHANCE_RECORD_S),
    "Chance-50": dict(set={"chance": 0.5, "rate": SIXTEENTH / 6}, order=(60, 64, 67), step=SIXTEENTH, left_out=True, seconds=CHANCE_RECORD_S),
    "Up": dict(set={}, order=(60, 64, 67)),
    "Down": dict(set={"mode": DOWN / 3}, order=(67, 64, 60)),
    "Up-Down": dict(set={"mode": UP_DOWN / 3}, order=(60, 64, 67, 64)),
    "Octaves-2": dict(set={"octaves": 2 / 3}, order=(60, 64, 67, 72, 76, 79)),
    "Rate-16th": dict(set={"rate": SIXTEENTH / 6}, order=(60, 64, 67), step=SIXTEENTH),
    "Swing": dict(set={"swing": 0.5}, order=(60, 64, 67), swing=0.5),
    "Ratchet-3": dict(set={"ratchet": 2 / 3, "gate": 0.5}, order=(60, 64, 67), ratchet=3),
    "Gate-Short": dict(set={"gate": 0.25}, order=(60, 64, 67), gate=0.25),
    "Chance-0": dict(set={"chance": 0.0}, order=(), silent=True),
    "Off-Chord": dict(set={"on": 0.0}, order=(), chord=True),
}
# Played by a new engine, before anything reset it.
FIRST = ("Random", "Chance-50")
RECORDINGS = {name: [f"arp_{name.lower().replace('-', '_')}"] for name in TESTS}
DEFAULTS = {"mode": 0.0, "octaves": 1 / 3, "rate": EIGHTH / 6, "swing": 0.0, "ratchet": 0.0, "chance": 1.0, "gate": 0.75, "on": 1.0}


def get_result_recording_map() -> dict[str, list[str]]:
    return dict(_RECORDING_MAP)


def note_hz(note: int) -> float:
    return 440.0 * 2.0 ** ((note - 69) / 12.0)


def which_note(signal: np.ndarray, sr: int, notes) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """For every 2 ms: the time, which of `notes` sounds (-1: none), and the level of the loudest in dB."""
    window = int(round(WINDOW_S * sr))
    hop = int(round(HOP_S * sr))
    starts = np.arange(0, len(signal) - window, hop)
    taper = np.hanning(window)
    t = np.arange(window) / sr
    probes = np.array([np.exp(-2j * np.pi * note_hz(n) * t) * taper for n in notes])  # (notes, window)
    frames = np.lib.stride_tricks.sliding_window_view(signal, window)[::hop][: len(starts)]
    level = np.abs(frames @ probes.T) * (2.0 / taper.sum())  # amplitude of each note in each frame
    loudest = level.argmax(axis=1)
    top = level.max(axis=1)
    level_db = 20.0 * np.log10(top + 1e-12)
    sounding = np.where(level_db > level_db.max() - 26.0, loudest, -1)
    return (starts + window / 2) / sr, sounding, level_db


def runs_of(times: np.ndarray, sounding: np.ndarray, notes, shortest_s: float = 0.008) -> list[tuple[int, float, float]]:
    """The stretches in which one note sounds: (note, begins, ends). Shorter ones than 8 ms are the turn between two notes."""
    out = []
    begin = 0
    for i in range(1, len(sounding) + 1):
        if i == len(sounding) or sounding[i] != sounding[begin]:
            if sounding[begin] >= 0 and times[i - 1] - times[begin] >= shortest_s:
                out.append((int(notes[sounding[begin]]), float(times[begin]), float(times[i - 1] + HOP_S)))
            begin = i
    return out


def onsets_of(runs: list[tuple[int, float, float]]) -> list[tuple[int, float]]:
    """Where a note begins: a run after silence or after another note. Two runs of one note with nothing between are one."""
    out = []
    for note, begins, ends in runs:
        if out and out[-1][0] == note and begins - out[-1][2] < 0.006:
            out[-1] = (note, out[-1][1], ends)
            continue
        out.append((note, begins, ends))
    return [(note, begins) for note, begins, _ in out]


def follows(order, heard) -> bool:
    """`heard` goes round `order`, wherever it starts."""
    if len(heard) < len(order) + 2:
        return False
    for shift in range(len(order)):
        if all(heard[i] == order[(i + shift) % len(order)] for i in range(len(heard))):
            return True
    return False


def random_fault(keys, heard) -> str | None:
    """Why `heard` is not `keys` drawn by chance; None if it may be. A pattern that goes round repeats no key."""
    counts = {key: heard.count(key) for key in keys}
    again = sum(a == b for a, b in zip(heard, heard[1:]))
    said = ", ".join(f"{key} {count} times" for key, count in counts.items()) + f", the key before again {again} times"
    if min(counts.values()) < EACH_KEY_AT_LEAST or again < REPEATS_AT_LEAST:
        return f"{said} in {len(heard)} steps (each key at least {EACH_KEY_AT_LEAST} times, again at least {REPEATS_AT_LEAST})"
    return None


def left_out_fault(order, inner, step_s: float) -> tuple[str | None, float]:
    """Why these notes are not `order` with half of its steps left out (None if they may be), and the share that played.

    A step that is left out counts: the pattern goes on without it. The first and the last note played by themselves
    being the ends, the share is that of the steps between them."""
    if len(inner) < 3:
        return f"{len(inner)} notes are too few for a share", 0.0
    places = np.round((np.array([at for _, at in inner]) - inner[0][1]) / step_s).astype(int)
    between = int(places[-1]) - 1
    share = (len(inner) - 2) / between if between > 0 else 1.0
    start = order.index(inner[0][0])
    wrong = [note for (note, _), place in zip(inner, places) if note != order[(start + place) % len(order)]]
    if wrong:
        return f"{len(wrong)} of {len(inner)} notes are not the ones of their step round {list(order)}", share
    if not PLAYED_SHARE[0] <= share <= PLAYED_SHARE[1]:
        return f"{share:.0%} of {between} steps played (wanted {PLAYED_SHARE[0]:.0%} to {PLAYED_SHARE[1]:.0%})", share
    return None, share


def step_score(mean_ms: float, worst_ms: float) -> int:
    if mean_ms <= 1.0 and worst_ms <= 5.0:
        return 10
    if mean_ms <= 2.0 and worst_ms <= 8.0:
        return 9
    if mean_ms <= 4.0 and worst_ms <= 12.0:
        return 8
    return 5


def judge_one(name: str, signal: np.ndarray, sr: int) -> dict:
    """What one recording says about its test."""
    spec = TESTS[name]
    result = {"name": name, "gate": "quality"}
    step_s = STEP_BEATS[spec.get("step", EIGHTH)] * 60.0 / BPM

    if spec.get("silent"):
        peak_db = 20.0 * np.log10(np.abs(signal).max() + 1e-12)
        # Nothing may sound: a note that slipped through is 9 dB lower than it was.
        ok = peak_db < at_voice_level(-60.0)
        return {**result, "objective_score": 10 if ok else 0, "passed": ok, "detail": f"highest sample {peak_db:.1f} dB (nothing may sound)"}

    if spec.get("chord"):
        middle = signal[int(0.5 * sr): int(1.5 * sr)]
        _, _, _ = which_note(middle, sr, CHORD)
        taper = np.hanning(len(middle))
        t = np.arange(len(middle)) / sr
        levels = [20.0 * np.log10(np.abs(np.sum(middle * taper * np.exp(-2j * np.pi * note_hz(n) * t))) * 2.0 / taper.sum() + 1e-12) for n in CHORD]
        ok = max(levels) - min(levels) < 3.0 and min(levels) > -40.0
        return {**result, "objective_score": 10 if ok else 0, "passed": ok,
                "detail": "the three notes together at " + ", ".join(f"{level:.1f}" for level in levels) + " dB (within 3 dB of each other)"}

    notes = sorted(set(spec["order"]))
    times, sounding, _ = which_note(signal, sr, notes)
    runs = runs_of(times, sounding, notes)
    onsets = onsets_of(runs)
    # The first and the last note may be cut by the recording.
    inner = onsets[1:-1]
    ratchet = spec.get("ratchet", 1)
    heard = [note for note, _ in inner]
    per_step = heard[::ratchet] if ratchet > 1 else heard
    if ratchet > 1:
        # Every note `ratchet` times: bring the list to where a step begins.
        for shift in range(ratchet):
            groups = [heard[i:i + ratchet] for i in range(shift, len(heard) - ratchet + 1, ratchet)]
            if groups and all(len(set(group)) == 1 for group in groups):
                per_step = [group[0] for group in groups]
                inner = inner[shift:]
                break
        else:
            return {**result, "objective_score": 0, "passed": False, "detail": f"not {ratchet} of each note: {heard[:12]}"}
    said = ""
    if spec.get("random"):
        if fault := random_fault(spec["order"], per_step):
            return {**result, "objective_score": 0, "passed": False, "detail": fault}
        said = "drawn by chance, " + ", ".join(f"{key} {per_step.count(key)} times" for key in spec["order"]) + "; "
    elif spec.get("left_out"):
        fault, share = left_out_fault(spec["order"], inner, step_s)
        if fault:
            return {**result, "objective_score": 0, "passed": False, "detail": fault}
        said = f"{share:.0%} of the steps played; "
    elif not follows(spec["order"], per_step):
        return {**result, "objective_score": 0, "passed": False, "detail": f"order {per_step[:12]}, wanted round {list(spec['order'])}"}

    begins = np.array([begins for _, begins in inner])
    gaps = np.diff(begins)
    sub_s = step_s / ratchet
    if spec.get("swing"):
        # Long and short alternate; which comes first depends on where the recording began.
        long_s, short_s = sub_s * (1.0 + 0.5 * spec["swing"]), sub_s * (1.0 - 0.5 * spec["swing"])
        a = np.array([long_s if i % 2 == 0 else short_s for i in range(len(gaps))])
        b = np.array([short_s if i % 2 == 0 else long_s for i in range(len(gaps))])
        wanted = a if np.abs(gaps - a).sum() <= np.abs(gaps - b).sum() else b
    elif spec.get("left_out"):
        wanted = np.round(gaps / sub_s) * sub_s
    else:
        wanted = np.full(len(gaps), sub_s)
    off_ms = (gaps - wanted) * 1000.0
    mean_ms, worst_ms = float(abs(off_ms.mean())), float(np.abs(off_ms).max())
    score = step_score(mean_ms, worst_ms)
    detail = said + (f"{len(per_step)} steps round {list(spec['order'])}; a step is {gaps.mean() * 1000:.2f} ms "
              f"(should be {wanted.mean() * 1000:.2f}), off by {worst_ms:.1f} ms at most")

    if spec.get("gate"):
        # How long a note sounds, as a share of its step (its release counts in: the envelope is set short).
        lengths = np.array([ends - begins for _, begins, ends in runs[1:-1]])
        share = float(np.median(lengths) / step_s)
        ok = abs(share - spec["gate"]) <= 0.12
        detail += f"; a note sounds for {share:.2f} of its step (gate {spec['gate']:.2f})"
        if not ok:
            score = min(score, 5)
    return {**result, "objective_score": score, "passed": score >= TARGET, "detail": detail,
            "step_ms": float(gaps.mean() * 1000.0), "step_off_ms": worst_ms}


def judge(load) -> list[dict]:
    results = []
    for name in TESTS:
        loaded = load(RECORDINGS[name][0])
        if loaded is None:
            results.append({"name": name, "gate": "quality", "objective_score": 0, "passed": False, "detail": "no recording"})
            continue
        left, right, sr = loaded
        results.append(judge_one(name, 0.5 * (np.asarray(left, dtype=np.float64) + np.asarray(right, dtype=np.float64)), sr))
    return results


def score_ur22_semantic(results: list[dict], calibration: dict) -> None:
    """Judge the loopback recordings by the same measurements as the captures; the lower score stands."""
    from ..core.capture import load_ur22_segment

    def load(name: str):
        return load_ur22_segment(name, calibration=calibration)

    by_name = {result.get("name"): result for result in results}
    for judged in judge(load):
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


def _new_engine(adapter: TransportAdapter) -> str:
    """Start the engine again where the suite may, else reset it. Says which of the two the first tests are asked of."""
    from .oscillators import _restart_remote_engine, _why_no_engine_restart

    refused = _why_no_engine_restart()
    if refused is not None:
        adapter.reset()
        return f"after a reset; a new engine was not asked ({refused})"
    adapter._forget()  # what the engine before it held
    _restart_remote_engine(adapter)
    time.sleep(1.0)
    return "a new engine, before any reset"


def run_arp_suite(adapter: TransportAdapter, calibration: dict) -> list[dict]:
    """Run the tests of the arpeggiator."""
    fixture = adapter.fixture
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

    def sound():
        sp(fixture.get("osc_engine", 10), SINE)
        sp(fixture.get("osc_level", 13), 1.0)
        sp(28, 1.0)  # filter_bypass: the plain oscillator
        # A note begins and ends at once: what is measured is the arpeggiator, not the envelope.
        sp(fixture.get("env_attack", 40), 0.001)
        sp(fixture.get("env_decay", 41), 0.05)
        sp(fixture.get("env_sustain", 42), 1.0)
        sp(fixture.get("env_release", 43), 0.005)
        sp(fixture.get("master_volume", 5), 0.3)

    asked = _new_engine(adapter)
    sound()
    ordered = sorted(TESTS.items(), key=lambda test: test[0] not in FIRST)
    for number, (name, spec) in enumerate(ordered, start=1):
        if number == len(FIRST) + 1:
            adapter.reset()
            sound()
        print(f"\n  [{number}/{len(TESTS)}] {name}...")
        for key, value in {**DEFAULTS, **spec["set"]}.items():
            sp(PARAM[key], value)
        flush()
        for note in CHORD:
            adapter.note_on(note, 100)
            time.sleep(0.005)
        time.sleep(0.6)
        # The adapter's connection as it is now: the one before the restart led to the engine that was stopped.
        path = record_raw(adapter.ws_send, RECORDINGS[name][0], spec.get("seconds", RECORD_S))
        for note in CHORD:
            adapter.note_off(note)
        time.sleep(0.4)
        captures[RECORDINGS[name][0]] = load_capture(path)

    sp(PARAM["on"], 0.0)
    adapter.reset()

    results = judge(lambda recording: captures.get(recording))
    for result in results:
        if result["name"] in FIRST:
            result["detail"] += f"; {asked}"
    for result in results:
        print(f"    {result['name']:<12} {result['objective_score']:>4}  {result['detail']}")
    passed = sum(1 for result in results if result["passed"])
    print(f"\n  ═══ ARPEGGIATOR: {passed}/{len(results)} passed ═══")
    return results
