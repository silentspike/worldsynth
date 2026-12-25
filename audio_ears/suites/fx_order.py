"""The order of the effects, on the running engine.

  Dist-Reverb      the distortion in front of the reverb: every note is distorted by itself
  Reverb-Dist      the reverb in front of the distortion: what the room holds of one note is
                   distorted together with the next, and tones appear that neither note has
  No-Order         a number that is no order is refused: the order that was asked for before it
                   stays, the reverb in front of the distortion. The engine is asked which order it
                   holds, before and after the number; without the first there is no verdict
  Switch-Heard     distortion and formant change places in front of a delay, under a held note:
                   the sound is gone for a moment and back, and no click then or in the echoes
                   of that moment
  Switch-Unheard   the order changes while no effect is in the signal: nothing is heard of it

Until WP-497 the engine ran its effects in one fixed order; the cards of
the UI could be moved, and nothing came of it. The order is one parameter
(fx_order): the number of the order among the 40320 there are, counted as a
dictionary would list them (`order_number`).

The measure for the order: two notes one after the other, a major third
apart, with a pause between them. A distortion makes tones at the
differences of what it gets at the same time (2 f1 - f2 and f2 - f1):
325.6 Hz and 114.4 Hz for 440 Hz and 554.4 Hz, which are partials of
neither note. In front of the reverb the distortion never has both notes;
behind it, it has the second note and what the room still holds of the
first.
"""
import json
import threading
import time

import numpy as np

from ..core.capture import record_raw, load_capture
from ..core.transport import TransportAdapter
from ..core.reading import TARGET
from ..core.ws import engine_param_values, ws_connect, ws_send_text

_RECORDING_MAP: dict[str, list[str]] = {}

SINE = 0
FIRST_NOTE, SECOND_NOTE = 69, 73  # 440 Hz and 554.4 Hz
PARAM_ORDER = 264
PARAM_DIST_DRIVE, PARAM_DIST_MIX = 71, 72
PARAM_REVERB_MIX, PARAM_REVERB_DECAY = 61, 63
PARAM_DELAY_MIX, PARAM_DELAY_TIME_L, PARAM_DELAY_TIME_R = 65, 66, 84
PARAM_FORMANT_MIX = 81
# engine.FxKind
VOCODER, DISTORTION, FORMANT, PHASER, CHORUS, DELAY, REVERB, WIDTH = range(8)
# The vocoder (WP-451) is kind 0 and first in the default order: the numbers of
# the orders of the seven before it (0 to 5039) name the same orders. It rests
# at its mix of zero and stands first in every order here.
FIXED = (VOCODER, DISTORTION, FORMANT, PHASER, CHORUS, DELAY, REVERB, WIDTH)
REVERB_FIRST = (VOCODER, REVERB, FORMANT, PHASER, CHORUS, DELAY, DISTORTION, WIDTH)
DELAY_FIRST = (VOCODER, DELAY, FORMANT, PHASER, CHORUS, DISTORTION, REVERB, WIDTH)
# The formant in front of the distortion; the delay stays behind both. What
# comes after the delay is linear in both orders, so that what the delay
# gives back is in the output as it is: the output of a change is at most
# the new sound and the echoes of the old one added. (With the distortion
# behind the delay, the echoes of the old sound drive it harder for a
# moment, and the wave is rightly steeper than either sound by itself.)
FORMANT_FIRST = (VOCODER, FORMANT, DISTORTION, PHASER, CHORUS, DELAY, REVERB, WIDTH)

FX_ORDERS = 40320  # engine.FX_ORDERS: 8!
NO_ORDER = 50000  # above the last order: a choice there is not, which the engine refuses (param.within_range)

# The first note ends at MOVE_AT_S and the second starts PAUSE_S later (the
# release of the first is 5 ms: a distortion in front of the room never has
# both); what is measured lies after it.
MOVE_AT_S = 0.8
PAUSE_S = 0.04
RECORD_S = 2.0
# The delay of the switch test: its echoes of the moment of the change lie in the recording.
SWITCH_DELAY_S = 0.12
# Reverb in front of the distortion and behind it: the tones between the notes this far apart at least.
ORDERS_APART_DB = 20.0
TESTS = {
    "Dist-Reverb": dict(recording="fxo_dist_reverb", kind="notes", order=FIXED),
    "Reverb-Dist": dict(recording="fxo_reverb_dist", kind="notes", order=REVERB_FIRST),
    "No-Order": dict(recording="fxo_no_order", kind="notes", order=REVERB_FIRST, spoil=True),
    "Switch-Heard": dict(recording="fxo_switch_heard", kind="switch", heard=True),
    "Switch-Unheard": dict(recording="fxo_switch_unheard", kind="switch", heard=False),
}
RECORDINGS = {name: spec["recording"] for name, spec in TESTS.items()}
# The two notes through the reverb with the distortion out of the signal:
# what lies between the notes without any distortion (the room moves its
# delays a little, and that alone puts something there). A distortion
# that has one note at a time adds nothing to it.
REFERENCE = "fxo_no_distortion"


def get_result_recording_map() -> dict[str, list[str]]:
    return dict(_RECORDING_MAP)


def note_hz(note: int) -> float:
    return 440.0 * 2.0 ** ((note - 69) / 12.0)


def order_number(kinds) -> int:
    """The number of an order of the eight effects, as the engine counts them (engine.fx_order_index)."""
    kinds = [int(kind) for kind in kinds]
    if sorted(kinds) != list(range(len(FIXED))):
        raise ValueError(f"not an order of the eight effects: {kinds}")
    number, orders_of_the_rest = 0, FX_ORDERS
    for place, kind in enumerate(kinds):
        orders_of_the_rest //= len(kinds) - place
        number += sum(1 for later in kinds[place + 1:] if later < kind) * orders_of_the_rest
    return number


# ── measurements ─────────────────────────────────────────────────────

def between_the_notes_db(signal: np.ndarray, sr: int, start_s: float, end_s: float) -> float:
    """The tones a distortion makes of the two notes together (2 f1 - f2 and f2 - f1), against the second note."""
    piece = np.asarray(signal[int(start_s * sr): int(end_s * sr)], dtype=np.float64)
    if len(piece) < sr // 10:
        return 0.0
    spectrum = np.abs(np.fft.rfft(piece * np.hanning(len(piece)))) ** 2
    hz = np.fft.rfftfreq(len(piece), 1.0 / sr)
    f1, f2 = note_hz(FIRST_NOTE), note_hz(SECOND_NOTE)

    def band(centre: float) -> float:
        return float(spectrum[np.abs(hz - centre) <= 12.0].sum())

    note = band(f2)
    if note <= 0.0:
        return 0.0
    return float(10.0 * np.log10(max(band(2.0 * f1 - f2) + band(f2 - f1), 1e-30) / note))


# The level is read over two periods of the held note (4.5 ms): a window
# that cuts a period reads the place in the wave, not the level.
LEVEL_WINDOW_S = 2.0 / note_hz(FIRST_NOTE)


def short_levels(signal: np.ndarray, sr: int, start_s: float, end_s: float, window_s: float = LEVEL_WINDOW_S) -> np.ndarray:
    """The level in windows of two periods of the note, each a half window on from the one before."""
    piece = np.asarray(signal[int(start_s * sr): int(end_s * sr)], dtype=np.float64)
    width = max(8, int(round(window_s * sr)))
    hop = width // 2
    if len(piece) < width:
        return np.array([])
    return np.array([np.sqrt(np.mean(piece[at: at + width] ** 2)) for at in range(0, len(piece) - width, hop)])


def sharpest(signal: np.ndarray, sr: int, start_s: float, end_s: float) -> float:
    """The largest bend of the wave from sample to sample: what a click is made of."""
    piece = np.asarray(signal[max(0, int(start_s * sr)): int(end_s * sr)], dtype=np.float64)
    if len(piece) < 3:
        return 0.0
    return float(np.max(np.abs(np.diff(piece, 2))))


def gliding_level(signal: np.ndarray, sr: int, start_s: float, end_s: float, window_s: float = 0.002) -> np.ndarray:
    """The level over 2 ms, at every sample: short enough to see the moment a change of the order is silent."""
    piece = np.asarray(signal[int(start_s * sr): int(end_s * sr)], dtype=np.float64)
    width = max(8, int(round(window_s * sr)))
    if len(piece) < width:
        return np.array([])
    summed = np.concatenate(([0.0], np.cumsum(piece ** 2)))
    return np.sqrt(np.maximum(summed[width:] - summed[:-width], 0.0) / width)


def judge_one(name: str, signal: np.ndarray, sr: int) -> dict:
    spec = TESTS[name]
    result = {"name": name, "gate": "quality"}
    if np.max(np.abs(signal)) <= 1e-5:
        return {**result, "objective_score": 0, "passed": False, "detail": "no tone"}

    if spec["kind"] == "notes":
        between = between_the_notes_db(signal, sr, MOVE_AT_S + 0.15, MOVE_AT_S + 0.75)
        if spec["order"] == REVERB_FIRST:
            # The distortion has both notes: the tones between them are there.
            score = 10 if between >= -30.0 else 9 if between >= -35.0 else 8 if between >= -40.0 else 4 if between >= -50.0 else 0
            said = ("a number that is no order, sent with the reverb in front of the distortion: it stays in front"
                    if spec.get("spoil") else "the reverb in front of the distortion")
        else:
            # The distortion has one note at a time: nothing between them.
            score = 10 if between <= -60.0 else 9 if between <= -55.0 else 8 if between <= -50.0 else 4 if between <= -40.0 else 0
            said = "the distortion in front of the reverb"
        return {**result, "objective_score": score, "passed": score >= TARGET, "between_db": between,
                "detail": f"{said}: tones between the two notes at {between:.1f} dB against the second note"}

    steady_levels = short_levels(signal, sr, 0.2, MOVE_AT_S - 0.1)
    if len(steady_levels) == 0:
        return {**result, "objective_score": 0, "passed": False, "detail": "recording too short"}
    steady = float(np.median(steady_levels))
    if spec["heard"]:
        search_from = MOVE_AT_S - 0.02
        level = gliding_level(signal, sr, search_from, MOVE_AT_S + 0.4)
        if len(level) == 0:
            return {**result, "objective_score": 0, "passed": False, "detail": "recording too short"}
        lowest = float(level.min()) / steady
        dip_at = search_from + (float(np.argmin(level)) + 0.5 * 0.002 * sr) / sr
        back = float(np.median(short_levels(signal, sr, dip_at + 0.03, dip_at + 0.13))) / steady
        # A click is a bend sharper than the two sounds have together (the
        # new one and the echoes of the old one are both in the output for a
        # while). It is looked for at the change and where the delay plays
        # that moment back: an effect that remembers would keep a step it
        # was given and play it later, at full level.
        bend_steady = sharpest(signal, sr, 0.2, MOVE_AT_S - 0.1) + sharpest(signal, sr, RECORD_S - 0.5, RECORD_S - 0.05)
        bend_change = sharpest(signal, sr, dip_at - 0.02, dip_at + 0.03)
        bend_echo = max(sharpest(signal, sr, dip_at + echo * SWITCH_DELAY_S - 0.02, dip_at + echo * SWITCH_DELAY_S + 0.03)
                        for echo in (1, 2, 3))
        clicks = max(bend_change, bend_echo) / max(bend_steady, 1e-12)
        silent = lowest <= 0.05
        returned = back >= 0.5
        score = 0 if not (silent and returned) else 10 if clicks <= 1.1 else 9 if clicks <= 1.3 else 8 if clicks <= 1.6 else 3
        return {**result, "objective_score": score, "passed": score >= TARGET, "lowest": lowest, "back": back, "bend_ratio": clicks,
                "bend_change": bend_change / max(bend_steady, 1e-12), "bend_echo": bend_echo / max(bend_steady, 1e-12),
                "detail": f"distortion and formant change places in front of a delay: the level goes down to {lowest:.3f} of what it was "
                          f"and is back at {back:.2f}; the sharpest bend of the wave is {bend_change / max(bend_steady, 1e-12):.2f} times "
                          f"the one of the two settled sounds together at the change and {bend_echo / max(bend_steady, 1e-12):.2f} times in its three echoes"}
    after_levels = short_levels(signal, sr, MOVE_AT_S - 0.02, MOVE_AT_S + 0.4)
    if len(after_levels) == 0:
        return {**result, "objective_score": 0, "passed": False, "detail": "recording too short"}
    lowest = float(after_levels.min()) / steady
    highest = float(after_levels.max()) / steady
    still = lowest >= 0.98 and highest <= 1.02
    score = 10 if still else 8 if (lowest >= 0.95 and highest <= 1.05) else 0
    return {**result, "objective_score": score, "passed": score >= TARGET, "lowest": lowest, "highest": highest,
            "detail": f"the order changes with no effect in the signal: the level stays between {lowest:.3f} and {highest:.3f} of what it was"}


def judge(load, held: tuple | None = None) -> list[dict]:
    """Every test by its recording; `held`: the numbers of the order the engine told before and after the one that is none."""
    results = []
    for name, recording in RECORDINGS.items():
        loaded = load(recording)
        if loaded is None:
            results.append({"name": name, "gate": "quality", "objective_score": 0, "passed": False, "detail": "no recording"})
            continue
        left, right, sr = loaded
        results.append(judge_one(name, 0.5 * (np.asarray(left, dtype=np.float64) + np.asarray(right, dtype=np.float64)), sr))
    reference = load(REFERENCE)
    if reference is not None:
        left, right, sr = reference
        floor = between_the_notes_db(0.5 * (np.asarray(left, dtype=np.float64) + np.asarray(right, dtype=np.float64)), sr,
                                     MOVE_AT_S + 0.15, MOVE_AT_S + 0.75)
        above_the_floor(results, floor)
    else:
        without_the_floor(results)
    apart(results)
    refused(results, held)
    return results


def held_against_the_room(result: dict) -> bool:
    """Whether its verdict asks what the room leaves between the notes without a distortion."""
    spec = TESTS.get(result.get("name"), {})
    return spec.get("kind") == "notes" and spec.get("order") != REVERB_FIRST and "between_db" in result


def without_the_floor(results: list[dict]) -> None:
    """Without the notes that had no distortion there is nothing to hold it against. The fixed bounds stood instead."""
    for result in filter(held_against_the_room, results):
        result.update(objective_score=0, passed=False, detail=f"no verdict, no recording of: {REFERENCE}; {result['detail']}")


def above_the_floor(results: list[dict], floor_db: float) -> None:
    """The distortion in front of the room, against the same notes without a distortion.

    A fixed bound would be a bound on the room: with more of it in the mix,
    more lies between the notes, distortion or not.
    """
    for result in filter(held_against_the_room, results):
        above = result["between_db"] - floor_db
        score = 10 if above <= 3.0 else 9 if above <= 6.0 else 8 if above <= 10.0 else 4 if above <= 15.0 else 0
        result["above_floor_db"] = above
        result["objective_score"] = score
        result["passed"] = score >= TARGET
        result["detail"] += f"; without a distortion {floor_db:.1f} dB lie there: {above:+.1f} dB"


def apart(results: list[dict]) -> None:
    """The two orders against each other: what tells them apart is how far apart they are.

    Each has its own bound, and both could be met by an engine that knows
    one order only (a little of the first note always reaches the room
    with the second). The reverb in front of the distortion has to make
    the tones between the notes ORDERS_APART_DB stronger than behind it.
    """
    by_name = {result["name"]: result for result in results}
    front = by_name.get("Dist-Reverb")
    for behind in (by_name.get("Reverb-Dist"), by_name.get("No-Order")):
        if not front or not behind or "between_db" not in front or "between_db" not in behind:
            continue
        gap = behind["between_db"] - front["between_db"]
        behind["apart_db"] = gap
        behind["detail"] += f"; {gap:.1f} dB above the other order"
        if gap < ORDERS_APART_DB:
            behind["objective_score"] = 0
            behind["passed"] = False
            behind["detail"] += f" ({ORDERS_APART_DB:.0f} dB are asked for: the order is not heard)"


def _said(number: float | None) -> str:
    return "(no answer)" if number is None else f"{number:g}"


def refused(results: list[dict], held: tuple | None) -> None:
    """What the engine held of the order around the number that is none.

    The sound alone does not say it. Did the reverb never come to the front,
    nothing was there to be kept, and the test says nothing of the number.
    """
    result = next((result for result in results if result["name"] == "No-Order"), None)
    if result is None:
        return
    asked, (before, after) = order_number(REVERB_FIRST), held or (None, None)
    result["held"] = (before, after)
    if before != asked:
        result.update(objective_score=0, passed=False, detail=f"no verdict, the engine held order {_said(before)} and not {asked} "
                      f"when {NO_ORDER} was sent; {result['detail']}")
    elif after != asked:
        result.update(objective_score=0, passed=False, detail=f"{NO_ORDER} is no order, and the engine left order {asked} for {_said(after)}; {result['detail']}")
    else:
        result["detail"] += f"; the engine holds order {asked} before {NO_ORDER} and after it"


def score_ur22_semantic(results: list[dict], calibration: dict) -> None:
    """Judge the loopback recordings by the same measurements as the captures; the lower score stands."""
    from ..core.capture import load_ur22_segment

    def load(name: str):
        return load_ur22_segment(name, calibration=calibration)

    by_name = {result.get("name"): result for result in results}
    for judged in judge(load, by_name.get("No-Order", {}).get("held")):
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


def run_fx_order_suite(adapter: TransportAdapter, calibration: dict) -> list[dict]:
    """Run the tests of the order of the effects."""
    fixture = adapter.fixture
    ws_send = adapter.ws_send
    _RECORDING_MAP.clear()
    _RECORDING_MAP.update({name: [recording] for name, recording in RECORDINGS.items()})
    captures: dict[str, tuple] = {}
    held = None

    def sp(param_id, value):
        adapter.set_param(param_id, value)

    def order(kinds):
        sp(PARAM_ORDER, order_number(kinds))

    def plain_sine():
        adapter.reset()
        sp(fixture.get("osc_engine", 10), SINE)
        sp(fixture.get("osc_level", 13), 1.0)
        sp(28, 1.0)  # filter_bypass
        sp(fixture.get("env_attack", 40), 0.005)
        sp(fixture.get("env_sustain", 42), 1.0)
        sp(fixture.get("env_release", 43), 0.005)
        sp(fixture.get("master_volume", 5), 1.0)
        order(FIXED)
        time.sleep(0.1)

    def send_no_order() -> tuple[float | None, float | None]:
        """What a client may send and no control of the window does: past the window, once what was set is in the engine."""
        def told():
            return engine_param_values([PARAM_ORDER]).get(PARAM_ORDER)
        adapter.flush_ui()
        before = told()
        client = ws_connect()
        try:
            ws_send_text(client, json.dumps({"cmd": "set_param", "id": PARAM_ORDER, "val": NO_ORDER}))
            time.sleep(0.1)
        finally:
            client.close()
        return before, told()

    def record(name: str, move) -> None:
        """Hold the first note, record, and call `move` MOVE_AT_S into the recording."""
        spec = TESTS[name]
        adapter.note_on(FIRST_NOTE, 127)
        time.sleep(0.3)
        box: dict = {}
        recorder = threading.Thread(target=lambda: box.update(path=record_raw(ws_send, spec["recording"], RECORD_S)))
        started = time.time()
        recorder.start()
        time.sleep(max(0.0, started + MOVE_AT_S - time.time()))
        move()
        recorder.join()
        adapter.note_off(FIRST_NOTE)
        adapter.note_off(SECOND_NOTE)
        time.sleep(0.6)
        captures[spec["recording"]] = load_capture(box["path"])

    def next_note():
        adapter.note_off(FIRST_NOTE)
        time.sleep(PAUSE_S)
        adapter.note_on(SECOND_NOTE, 127)

    total = len(TESTS)
    for number, name in enumerate(("Dist-Reverb", "Reverb-Dist", "No-Order"), start=1):
        print(f"\n  [{number}/{total}] {name}...")
        spec = TESTS[name]
        plain_sine()
        sp(PARAM_DIST_MIX, 1.0)
        sp(PARAM_DIST_DRIVE, 0.7)
        sp(PARAM_REVERB_MIX, 0.7)
        sp(PARAM_REVERB_DECAY, 0.4)
        order(spec["order"])
        if spec.get("spoil"):
            time.sleep(0.1)
            held = send_no_order()
        time.sleep(0.2)
        record(name, next_note)

    print("\n  [reference] the two notes without a distortion...")
    plain_sine()
    sp(PARAM_REVERB_MIX, 0.7)
    sp(PARAM_REVERB_DECAY, 0.4)
    time.sleep(0.2)
    adapter.note_on(FIRST_NOTE, 127)
    time.sleep(0.3)
    box: dict = {}
    recorder = threading.Thread(target=lambda: box.update(path=record_raw(ws_send, REFERENCE, RECORD_S)))
    started = time.time()
    recorder.start()
    time.sleep(max(0.0, started + MOVE_AT_S - time.time()))
    next_note()
    recorder.join()
    adapter.note_off(FIRST_NOTE)
    adapter.note_off(SECOND_NOTE)
    time.sleep(0.6)
    captures[REFERENCE] = load_capture(box["path"])

    print(f"\n  [4/{total}] Switch-Heard...")
    plain_sine()
    sp(PARAM_DIST_MIX, 1.0)
    sp(PARAM_DIST_DRIVE, 0.6)
    sp(PARAM_FORMANT_MIX, 1.0)
    sp(PARAM_DELAY_TIME_L, SWITCH_DELAY_S * 1000.0)
    sp(PARAM_DELAY_TIME_R, SWITCH_DELAY_S * 1000.0)
    sp(PARAM_DELAY_MIX, 0.4)
    time.sleep(0.4)
    record("Switch-Heard", lambda: order(FORMANT_FIRST))

    print(f"\n  [5/{total}] Switch-Unheard...")
    plain_sine()
    time.sleep(0.2)
    record("Switch-Unheard", lambda: order(DELAY_FIRST))

    order(FIXED)
    adapter.reset()

    results = judge(lambda recording: captures.get(recording), held)
    for result in results:
        print(f"    {result['name']:<15} {result['objective_score']:>4}  {result['detail']}")
    passed = sum(1 for result in results if result["passed"])
    print(f"\n  ═══ ORDER OF THE EFFECTS: {passed}/{len(results)} passed ═══")
    return results
