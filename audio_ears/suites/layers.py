"""The four layers, on the running engine (WP-499).

  B-As-A        layer B alone sounds as layer A alone with the same parameters: B is a
                whole synth of its own (AC-1)
  B-Only-B      a control of layer B changes B and nothing of A (AC-2)
  Split         a layer plays the keys of its range: below them A's sine, above B's saw (AC-3)
  Layered       one key plays two layers at once: A's sine and B's saw, each at its level
                (AC-3)
  Level         the level of a layer: B alone at half its level is 6.02 dB down, its colour
                kept (AC-3)
  Off-Rings     a layer switched off under a held note lets it ring out, it is not cut, and
                takes no new note (AC-3)

Until WP-499 only layer A reached the engine: every control of B, C and D
was without effect. A parameter of layer L is L * 1000 + its number in the
layer.

The measure for "the same sound" and "another sound": the levels of the
partials of a note, the level of the whole taken out (compare_partials).
"""
import threading
import time

import numpy as np

from ..analyzers.objective.spectrum import compare_partials, partial_levels_db
from ..core.capture import record_raw, load_capture
from ..core.transport import TransportAdapter
from ..core.reading import TARGET

_RECORDING_MAP: dict[str, list[str]] = {}

LAYER_STRIDE = 1000
# Numbers within a layer (src/engine/param.zig).
OSC_ENGINE, OSC_LEVEL = 10, 13
FILTER_BYPASS, FILTER_CUTOFF, FILTER_RESONANCE = 28, 31, 32
ENV_ATTACK, ENV_SUSTAIN, ENV_RELEASE = 40, 42, 43
MASTER_VOLUME = 5
LAYER_ON, LAYER_LEVEL, KEY_LOW, KEY_HIGH = 265, 266, 267, 268
SINE, SAW = 0, 1

LOW_NOTE, HIGH_NOTE = 48, 72  # 130.8 Hz and 523.3 Hz
NOTE = 57  # 220 Hz
RECORD_S = 1.2
OFF_AT_S = 0.4
OFF_RELEASE_S = 1.0
# Two recordings of one sound differ by less than this, two sounds by more (rms of the partials).
SAME_DB = 1.0
OTHER_DB = 2.0
# A layer level of 0.5 (a gain): 20 * log10(0.5).
HALF_LEVEL_DB = float(20.0 * np.log10(0.5))

TESTS = {
    "B-As-A": dict(recordings=("lay_a_alone", "lay_b_alone")),
    "B-Only-B": dict(recordings=("lay_low_before", "lay_low_after", "lay_high_before", "lay_high_after")),
    "Split": dict(recordings=("lay_split_low", "lay_split_high")),
    "Layered": dict(recordings=("lay_layered", "lay_layered_sine", "lay_layered_saw")),
    "Level": dict(recordings=("lay_level_full", "lay_level_half")),
    "Off-Rings": dict(recordings=("lay_off_rings",)),
}


def get_result_recording_map() -> dict[str, list[str]]:
    return dict(_RECORDING_MAP)


def note_hz(note: int) -> float:
    return 440.0 * 2.0 ** ((note - 69) / 12.0)


def in_layer(layer: int, number: int) -> int:
    return layer * LAYER_STRIDE + number


def mono(loaded) -> tuple[np.ndarray, int]:
    left, right, sr = loaded
    return 0.5 * (np.asarray(left, dtype=np.float64) + np.asarray(right, dtype=np.float64)), sr


def steady(signal: np.ndarray, sr: int) -> np.ndarray:
    """The held part of a recording of a note (the start and the end left out)."""
    return signal[int(0.3 * sr): int((RECORD_S - 0.1) * sr)]


def harmonic_share(signal: np.ndarray, sr: int, f0: float) -> float:
    """How much of the energy of a tone lies above its fundamental, in dB against the fundamental."""
    levels = partial_levels_db(signal, sr, f0, count=12)
    if len(levels) < 3:
        return -200.0
    power = 10.0 ** (levels / 10.0)
    return float(10.0 * np.log10(max(power[1:].sum(), 1e-30) / max(power[0], 1e-30)))


def short_levels(signal: np.ndarray, sr: int, start_s: float, end_s: float, window_s: float = 0.01) -> np.ndarray:
    window = max(1, int(window_s * sr))
    part = signal[int(start_s * sr): int(end_s * sr)]
    count = len(part) // window
    if count == 0:
        return np.array([])
    return np.sqrt(np.mean(part[: count * window].reshape(count, window) ** 2, axis=1))


def judge_one(name: str, loaded: dict) -> dict:
    """`loaded`: recording name -> (mono signal, sr) of the test's recordings."""
    result = {"name": name, "gate": "quality"}
    missing = [r for r in TESTS[name]["recordings"] if r not in loaded]
    if missing:
        return {**result, "objective_score": 0, "passed": False, "detail": f"no recording {', '.join(missing)}"}
    for recording in TESTS[name]["recordings"]:
        signal, _ = loaded[recording]
        if np.max(np.abs(signal)) <= 1e-5 and name != "Off-Rings":
            return {**result, "objective_score": 0, "passed": False, "detail": f"no tone in {recording}"}

    if name == "B-As-A":
        (a, sr), (b, _) = loaded["lay_a_alone"], loaded["lay_b_alone"]
        apart = compare_partials(steady(a, sr), steady(b, sr), sr, note_hz(NOTE))
        level = 20.0 * np.log10(max(np.sqrt(np.mean(steady(b, sr) ** 2)), 1e-12) / max(np.sqrt(np.mean(steady(a, sr) ** 2)), 1e-12))
        d = apart["difference_db"]
        score = 10 if d <= 0.5 and abs(level) <= 0.5 else 9 if d <= SAME_DB and abs(level) <= 1.0 else 0
        return {**result, "objective_score": score, "passed": score >= TARGET, "difference_db": d, "level_db": level,
                "detail": f"layer B alone against layer A alone, the same parameters: partials {d:.2f} dB apart (rms), "
                          f"level {level:+.2f} dB"}

    if name == "B-Only-B":
        sr = loaded["lay_low_before"][1]
        low = compare_partials(steady(loaded["lay_low_before"][0], sr), steady(loaded["lay_low_after"][0], sr), sr, note_hz(LOW_NOTE))
        high = compare_partials(steady(loaded["lay_high_before"][0], sr), steady(loaded["lay_high_after"][0], sr), sr, note_hz(HIGH_NOTE))
        a_kept = low["difference_db"] <= SAME_DB
        b_changed = high["difference_db"] >= OTHER_DB
        score = 10 if a_kept and b_changed and low["difference_db"] <= 0.5 else 9 if a_kept and b_changed else 0
        return {**result, "objective_score": score, "passed": score >= TARGET,
                "a_difference_db": low["difference_db"], "b_difference_db": high["difference_db"],
                "detail": f"the cutoff of layer B turned: layer A's note {low['difference_db']:.2f} dB apart from before, "
                          f"layer B's {high['difference_db']:.2f} dB"}

    if name == "Split":
        (low, sr), (high, _) = loaded["lay_split_low"], loaded["lay_split_high"]
        low_share = harmonic_share(steady(low, sr), sr, note_hz(LOW_NOTE))
        high_share = harmonic_share(steady(high, sr), sr, note_hz(HIGH_NOTE))
        # A's sine has next to nothing above its fundamental, B's saw a good part.
        sine = low_share <= -30.0
        saw = high_share >= -6.0
        score = 10 if sine and saw else 0
        return {**result, "objective_score": score, "passed": score >= TARGET, "low_share_db": low_share, "high_share_db": high_share,
                "detail": f"the key below the split (layer A, sine): partials above the fundamental at {low_share:.1f} dB; "
                          f"the key above it (layer B, saw): {high_share:.1f} dB"}

    if name == "Layered":
        sr = loaded["lay_layered"][1]
        f0 = note_hz(NOTE)
        both, sine, saw = (partial_levels_db(steady(loaded[r][0], sr), sr, f0, count=12)
                           for r in ("lay_layered", "lay_layered_sine", "lay_layered_saw"))
        partials = min(len(both), len(sine), len(saw))
        if partials < 3:
            return {**result, "objective_score": 0, "passed": False, "detail": "too few partials below Nyquist"}
        # B's saw is in the sound at its level: above the fundamental (where A's
        # sine has nothing) the partials are those of B alone.
        upper = float(np.sqrt(np.mean((both[1:partials] - saw[1:partials]) ** 2)))
        # A's sine is in it: at the fundamental the two add as two waves of one
        # frequency do, whatever their phases (between |a - b| and a + b; two
        # oscillators that start together can take from each other there), and
        # the fundamental is not B's alone. "Louder than A alone" was no measure:
        # the fundamental of a saw against a sine that starts with it lowered
        # the sum by 2.8 dB on the appliance.
        a_both, a_sine, a_saw = (10.0 ** (level / 20.0) for level in (both[0], sine[0], saw[0]))
        tolerance = 10.0 ** (SAME_DB / 20.0)
        summed = abs(a_sine - a_saw) / tolerance <= a_both <= (a_sine + a_saw) * tolerance
        a_heard = abs(both[0] - saw[0]) >= OTHER_DB
        score = 10 if upper <= 0.5 and summed and a_heard else 9 if upper <= SAME_DB and summed and a_heard else 0
        return {**result, "objective_score": score, "passed": score >= TARGET, "upper_db": upper,
                "fundamental_db": float(both[0] - sine[0]), "fundamental_vs_b_db": float(both[0] - saw[0]),
                "detail": f"one key, layers A (sine) and B (saw): partials above the fundamental {upper:.2f} dB from B alone (rms), "
                          f"fundamental {both[0] - sine[0]:+.1f} dB against A alone, {both[0] - saw[0]:+.1f} dB against B alone "
                          f"({'within' if summed else 'outside'} the sum of the two)"}

    if name == "Level":
        (full, sr), (half, _) = loaded["lay_level_full"], loaded["lay_level_half"]
        level = 20.0 * np.log10(max(np.sqrt(np.mean(steady(half, sr) ** 2)), 1e-12) / max(np.sqrt(np.mean(steady(full, sr) ** 2)), 1e-12))
        off = abs(level - HALF_LEVEL_DB)
        colour = compare_partials(steady(full, sr), steady(half, sr), sr, note_hz(NOTE))["difference_db"]
        score = 10 if off <= 0.3 and colour <= 0.5 else 9 if off <= 0.6 and colour <= SAME_DB else 0
        return {**result, "objective_score": score, "passed": score >= TARGET, "level_db": level, "colour_db": colour,
                "detail": f"layer B alone at half its level: {level:+.2f} dB (expected {HALF_LEVEL_DB:+.2f}), "
                          f"partials {colour:.2f} dB apart (rms)"}

    # Off-Rings: a held note of layer B, B switched off at OFF_AT_S, release OFF_RELEASE_S.
    signal, sr = loaded["lay_off_rings"]
    before = float(np.median(short_levels(signal, sr, OFF_AT_S - 0.25, OFF_AT_S - 0.05)))
    if before <= 1e-5:
        return {**result, "objective_score": 0, "passed": False, "detail": "no tone before the layer was switched off"}
    after = short_levels(signal, sr, OFF_AT_S, OFF_AT_S + 0.6)
    at_100ms = float(after[10]) / before if len(after) > 10 else 0.0
    at_500ms = float(after[50]) / before if len(after) > 50 else 1.0
    # Rings out: still there a tenth of a second later, falling; cut: gone at once.
    rings = at_100ms >= 0.2
    falls = at_500ms <= 0.8 * at_100ms
    end = float(np.median(short_levels(signal, sr, RECORD_S - 0.2, RECORD_S - 0.05))) / before
    score = 10 if rings and falls else 0
    return {**result, "objective_score": score, "passed": score >= TARGET, "at_100ms": at_100ms, "at_500ms": at_500ms, "end": end,
            "detail": f"layer B switched off under a held note: 100 ms later {at_100ms:.2f} of the level before, "
                      f"500 ms later {at_500ms:.2f}, at the end {end:.3f} (a new key in between: not heard)"}


def judge(load) -> list[dict]:
    loaded = {}
    for spec in TESTS.values():
        for recording in spec["recordings"]:
            got = load(recording)
            if got is not None:
                loaded[recording] = mono(got)
    return [judge_one(name, loaded) for name in TESTS]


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


def run_layers_suite(adapter: TransportAdapter, calibration: dict) -> list[dict]:
    """Run the tests of the four layers."""
    ws_send = adapter.ws_send
    _RECORDING_MAP.clear()
    _RECORDING_MAP.update({name: list(spec["recordings"]) for name, spec in TESTS.items()})
    captures: dict[str, tuple] = {}

    def sp(layer: int, number: int, value) -> None:
        adapter.set_param(in_layer(layer, number), value)

    def voice(layer: int, engine: int, cutoff: float | None = None, release: float = 0.01) -> None:
        sp(layer, OSC_ENGINE, engine)
        sp(layer, OSC_LEVEL, 1.0)
        if cutoff is None:
            sp(layer, FILTER_BYPASS, 1.0)
        else:
            sp(layer, FILTER_BYPASS, 0.0)
            sp(layer, FILTER_CUTOFF, cutoff)
            sp(layer, FILTER_RESONANCE, 0.3)
        sp(layer, ENV_ATTACK, 0.005)
        sp(layer, ENV_SUSTAIN, 1.0)
        sp(layer, ENV_RELEASE, release)

    def start() -> None:
        adapter.reset()
        adapter.set_param(MASTER_VOLUME, 0.5)

    def record(recording: str, notes, during=None, at_s: float = OFF_AT_S) -> None:
        """Hold `notes`, record RECORD_S, call `during` at_s into it."""
        adapter.flush_ui()
        time.sleep(0.2)
        box: dict = {}
        recorder = threading.Thread(target=lambda: box.update(path=record_raw(ws_send, recording, RECORD_S)))
        for note in notes:
            adapter.note_on(note, 110)
        started = time.time()
        recorder.start()
        if during is not None:
            time.sleep(max(0.0, started + at_s - time.time()))
            during()
        recorder.join()
        for note in notes:
            adapter.note_off(note)
        time.sleep(0.5)
        captures[recording] = load_capture(box["path"])

    total = len(TESTS)
    print(f"\n  [1/{total}] B-As-A...")
    start()
    voice(0, SAW, cutoff=1200.0)
    record("lay_a_alone", [NOTE])
    start()
    sp(0, LAYER_ON, 0.0)
    sp(1, LAYER_ON, 1.0)
    voice(1, SAW, cutoff=1200.0)
    record("lay_b_alone", [NOTE])

    print(f"\n  [2/{total}] B-Only-B...")
    start()
    sp(1, LAYER_ON, 1.0)
    for layer in (0, 1):
        voice(layer, SAW, cutoff=1500.0)
    sp(0, KEY_HIGH, 59)
    sp(1, KEY_LOW, 60)
    record("lay_low_before", [LOW_NOTE])
    record("lay_high_before", [HIGH_NOTE])
    sp(1, FILTER_CUTOFF, 6000.0)
    record("lay_low_after", [LOW_NOTE])
    record("lay_high_after", [HIGH_NOTE])

    print(f"\n  [3/{total}] Split...")
    start()
    sp(1, LAYER_ON, 1.0)
    voice(0, SINE)
    voice(1, SAW)
    sp(0, KEY_HIGH, 59)
    sp(1, KEY_LOW, 60)
    record("lay_split_low", [LOW_NOTE])
    record("lay_split_high", [HIGH_NOTE])

    print(f"\n  [4/{total}] Layered...")
    start()
    sp(1, LAYER_ON, 1.0)
    voice(0, SINE)
    voice(1, SAW)
    sp(1, LAYER_LEVEL, 0.5)
    record("lay_layered", [NOTE])
    sp(1, LAYER_ON, 0.0)
    record("lay_layered_sine", [NOTE])
    sp(0, LAYER_ON, 0.0)
    sp(1, LAYER_ON, 1.0)
    record("lay_layered_saw", [NOTE])

    print(f"\n  [5/{total}] Level...")
    start()
    sp(0, LAYER_ON, 0.0)
    sp(1, LAYER_ON, 1.0)
    voice(1, SAW, cutoff=1200.0)
    record("lay_level_full", [NOTE])
    sp(1, LAYER_LEVEL, 0.5)
    record("lay_level_half", [NOTE])

    print(f"\n  [6/{total}] Off-Rings...")
    start()
    sp(0, LAYER_ON, 0.0)
    sp(1, LAYER_ON, 1.0)
    voice(1, SAW, release=OFF_RELEASE_S)

    def switch_off() -> None:
        adapter.set_param(in_layer(1, LAYER_ON), 0.0)
        adapter.flush_ui()
        # A new key now goes to no layer: nothing of it may be heard.
        adapter.note_on(HIGH_NOTE, 110)

    record("lay_off_rings", [NOTE], during=switch_off)
    adapter.note_off(HIGH_NOTE)
    adapter.reset()

    results = judge(lambda recording: captures.get(recording))
    for result in results:
        print(f"    {result['name']:<12} {result['objective_score']:>4}  {result['detail']}")
    passed = sum(1 for result in results if result["passed"])
    print(f"\n  ═══ LAYERS: {passed}/{len(results)} passed ═══")
    return results
