"""The chord memory on the running engine: one key plays a chord.

  Major          one key with the intervals 4 and 7: the key, its major third and its fifth sound
  Off            switched off: the key alone
  Shared         two keys whose chords share a note; the first is let go: its notes end, the shared one stays
  Learned        five intervals, one of them downwards: all six notes
  Arpeggio       with the arpeggiator on, one key is an arpeggio of its chord, upwards

Until WP-497 the engine never called dsp/chord_memory.zig and the chord
buttons of the UI wrote into the resonator switch of the delay.
"""
import time

import numpy as np

from ..core.capture import record_raw, load_capture
from ..core.transport import TransportAdapter
from ..core.reading import TARGET
from . import arp

_RECORDING_MAP: dict[str, list[str]] = {}

SINE = 0
PARAM_CHORD_ON = 258
PARAM_INTERVAL_1 = 259  # to 263
PARAM_ARP_ON = 119
KEY = 60
# name: intervals set, what is played (lists of keys, each recorded once it sounds), the notes that have to sound in each recording
TESTS = {
    "Major": dict(on=True, intervals=(4, 7), sound=(60, 64, 67)),
    "Off": dict(on=False, intervals=(4, 7), sound=(60,)),
    "Shared": dict(on=True, intervals=(4, 7), shared=True, sound=(64, 68, 71)),
    "Learned": dict(on=True, intervals=(3, 7, 10, 14, -12), sound=(48, 60, 63, 67, 70, 74)),
    "Arpeggio": dict(on=True, intervals=(4, 7), arp=True, sound=(60, 64, 67)),
}
RECORDINGS = {name: [f"chord_{name.lower()}"] for name in TESTS}
# Every note a test could sound by mistake: the octave around the keys, a semitone apart.
CANDIDATES = tuple(range(46, 78))
RECORD_S = 1.2
ARP_RECORD_S = 3.0


def get_result_recording_map() -> dict[str, list[str]]:
    return dict(_RECORDING_MAP)


def note_levels(signal: np.ndarray, sr: int, start_s: float, end_s: float) -> dict[int, float]:
    """The size of a sine at every candidate note in a piece of a recording."""
    piece = np.asarray(signal[int(start_s * sr): int(end_s * sr)], dtype=np.float64)
    if len(piece) < int(0.2 * sr):
        return {note: 0.0 for note in CANDIDATES}
    window = np.hanning(len(piece))
    n = np.arange(len(piece))
    return {note: float(2.0 * abs(np.sum(window * piece * np.exp(-2j * np.pi * arp.note_hz(note) * n / sr))) / np.sum(window))
            for note in CANDIDATES}


def sounding(levels: dict[int, float]) -> tuple[int, ...]:
    """The notes within 12 dB of the loudest."""
    top = max(levels.values())
    if top <= 1e-5:
        return ()
    return tuple(note for note in CANDIDATES if levels[note] >= 0.25 * top)


def judge_one(name: str, signal: np.ndarray, sr: int) -> dict:
    spec = TESTS[name]
    result = {"name": name, "gate": "quality"}
    expected = tuple(sorted(spec["sound"]))
    if spec.get("arp"):
        # One note at a time, each a step long, in the order of the chord upwards.
        times, which, _ = arp.which_note(signal, sr, expected)
        heard = [note for note, _ in arp.onsets_of(arp.runs_of(times, which, expected))]
        ok = len(heard) >= 2 * len(expected) and arp.follows(expected, heard)
        score = 10 if ok else 0
        return {**result, "objective_score": score, "passed": ok,
                "detail": f"one key with the arpeggiator on: {len(heard)} notes, in the order {heard[:6]} (asked: {list(expected)} round and round)"}
    levels = note_levels(signal, sr, 0.3, RECORD_S - 0.1)
    heard = sounding(levels)
    ok = heard == expected
    if ok:
        sizes = [levels[note] for note in expected]
        spread_db = float(20.0 * np.log10(max(sizes) / min(sizes)))
        # The notes of a chord are struck alike.
        score = 10 if spread_db <= 1.0 else 9 if spread_db <= 2.0 else 8 if spread_db <= 3.0 else 5
        detail = f"sounding: {list(heard)}, within {spread_db:.2f} dB of one another"
    else:
        score = 0
        detail = f"sounding: {list(heard)}, asked: {list(expected)}"
    return {**result, "objective_score": score, "passed": score >= TARGET, "detail": detail}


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


def run_chord_suite(adapter: TransportAdapter, calibration: dict) -> list[dict]:
    """Run the tests of the chord memory."""
    fixture = adapter.fixture
    ws_send = adapter.ws_send
    _RECORDING_MAP.clear()
    _RECORDING_MAP.update(RECORDINGS)
    captures: dict[str, tuple] = {}

    def sp(param_id, value):
        adapter.set_param(param_id, value)

    adapter.reset()
    sp(fixture.get("osc_engine", 10), SINE)
    sp(fixture.get("osc_level", 13), 1.0)
    sp(28, 1.0)  # filter_bypass
    sp(fixture.get("env_attack", 40), 0.001)
    sp(fixture.get("env_decay", 41), 0.05)
    sp(fixture.get("env_sustain", 42), 1.0)
    sp(fixture.get("env_release", 43), 0.005)
    sp(fixture.get("master_volume", 5), 0.2)

    for number, (name, spec) in enumerate(TESTS.items(), start=1):
        print(f"\n  [{number}/{len(TESTS)}] {name}...")
        intervals = tuple(spec["intervals"]) + (0,) * (5 - len(spec["intervals"]))
        for offset, interval in enumerate(intervals):
            sp(PARAM_INTERVAL_1 + offset, interval)
        sp(PARAM_CHORD_ON, 1.0 if spec["on"] else 0.0)
        sp(PARAM_ARP_ON, 1.0 if spec.get("arp") else 0.0)
        time.sleep(0.1)
        adapter.note_on(KEY, 100)
        if spec.get("shared"):
            time.sleep(0.1)
            adapter.note_on(KEY + 4, 100)
            time.sleep(0.2)
            adapter.note_off(KEY)
        time.sleep(0.3)
        path = record_raw(ws_send, RECORDINGS[name][0], ARP_RECORD_S if spec.get("arp") else RECORD_S)
        adapter.note_off(KEY)
        adapter.note_off(KEY + 4)
        time.sleep(0.3)
        captures[RECORDINGS[name][0]] = load_capture(path)

    sp(PARAM_ARP_ON, 0.0)
    sp(PARAM_CHORD_ON, 0.0)
    for offset in range(5):
        sp(PARAM_INTERVAL_1 + offset, 0.0)
    adapter.reset()

    results = judge(lambda recording: captures.get(recording))
    for result in results:
        print(f"    {result['name']:<10} {result['objective_score']:>4}  {result['detail']}")
    passed = sum(1 for result in results if result["passed"])
    print(f"\n  ═══ CHORD MEMORY: {passed}/{len(results)} passed ═══")
    return results
