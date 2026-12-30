"""The two ways through the factory wavetable, on the running engine.

The factory table has four key frames (sine, saw, square, triangle). The
frame position can fade from key frame to key frame or travel along the
transport between them (parameter 215). One note is held while the position
goes through the table in sixteen places, once on each way, and what comes
out is held against what the mathematics says:

  Fade-Level       the level stays near the straight line between the key
                   frames and the fundamental never falls below that of the
                   weakest key frame (the saw stood upside down against the
                   sine: 9.6 dB were lost half-way and the fundamental was gone)
  Fade-Spectrum    the partials are those of the crossfade of the key frames
  Travel-Level     the level is the straight line
  Travel-Spectrum  the partials are those of the transport
  User-Travel      the user's own key frames (parameters from 700 on): two
                   key frames set here, the first partial alone and the fourth
                   alone; the oscillator plays them, and half-way between
                   them the second partial at the level between

The transport is computed here a second time, independently of the engine
(src/engine/optimal_transport.zig): the power of the partials is moved along
log k by the monotone coupling, shared between the two partials it lies
between, at a level that goes in a straight line.

Where a place begins in a recording the engine says: after each move of the
frame position the suite ends a key that never sounded, and the engine writes
the frame of that end beside the recording (core/take_events.py). Another such
mark goes before each move: the place before it lasts until there. By the clock
of the suite the places lay up to 0.3 s late on a computer that was too busy to
play in time, and a sound without fault was held against its neighbour's model.
The next move comes PLACE_S after the engine held the place, not by the clock:
through the window that took 52 ms at 33 of 37 moves and 144 ms at one, and with
the moves 400 ms apart hardly a place lasted as long as its window (2026-12-25).
"""
import json
import threading
import time

import numpy as np

from ..core import capture, take_events
from ..core.capture import record_raw, load_capture
from ..core.transport import TransportAdapter
from ..core.reading import TARGET

_RECORDING_MAP: dict[str, list[str]] = {}
# Where the places of each recording begin, in seconds (`places_of`).
_STARTS: dict[str, list[float]] = {}
# The recordings whose places are not known, and why: no measurement, and not passed.
_UNKNOWN: dict[str, str] = {}

WAVETABLE = 7
NOTE = 45  # 110 Hz
PARAM_FRAME, PARAM_WAY = 173, 215
PLACES = 16  # 0, 1/15 .. 1: the key frames are places 0, 5, 10, 15, the rest lie between frames of the table
KEY_PLACES = (0, 5, 10, 15)
LEAD_S, PLACE_S = 0.4, 0.4
# The longest a control may take until the engine holds a place. Slower is no measurement: the window stood still.
ARRIVES_S = 0.2
WINDOW = (0.20, 0.35)  # of each place, after the control has arrived
PARTIALS = 30  # compared with the model
TABLE_PARTIALS = 1023
RECORDINGS = {"fade": "wtm_fade", "travel": "wtm_travel"}
TESTS = ("Fade-Level", "Fade-Spectrum", "Travel-Level", "Travel-Spectrum", "User-Travel")
# The user's wavetable: which table is read, how many key frames, and their sine series.
PARAM_TABLE, PARAM_USER_KEYS, USER_BASE, USER_HARMONICS = 217, 218, 700, 32
USER_RECORDING = "wtm_user"
USER_PLACES = 5  # 0, 1/4 .. 1 of the way between the two key frames
USER_KEYS = ((1, 0.8), (4, 0.4))  # (partial, size) of each key frame


def get_result_recording_map() -> dict[str, list[str]]:
    return dict(_RECORDING_MAP)


# ── the model ────────────────────────────────────────────────────────

def key_frames() -> list[np.ndarray]:
    """Sine series of the four key frames, laid on one another: the saw is turned over."""
    k = np.arange(TABLE_PARTIALS + 1, dtype=float)
    k[0] = 1.0
    odd = np.arange(TABLE_PARTIALS + 1) % 2 == 1
    sine = np.zeros(TABLE_PARTIALS + 1)
    sine[1] = 1.0
    saw = 2.0 / (np.pi * k)
    square = np.where(odd, 4.0 / (np.pi * k), 0.0)
    sign = np.where((np.arange(TABLE_PARTIALS + 1) // 2) % 2 == 0, 1.0, -1.0)
    triangle = np.where(odd, 8.0 / (np.pi * k) ** 2 * sign, 0.0)
    for frame in (sine, saw, square, triangle):
        frame[0] = 0.0
    return [sine, saw, square, triangle]


def fade(a: np.ndarray, b: np.ndarray, t: float) -> np.ndarray:
    """Sizes of the partials of the crossfade."""
    return np.abs((1.0 - t) * a + t * b)


def travel(a: np.ndarray, b: np.ndarray, t: float) -> np.ndarray:
    """Sizes of the partials of the transport."""
    energy_a, energy_b = float(np.sum(a * a)), float(np.sum(b * b))
    left_a, left_b = a * a / energy_a, b * b / energy_b
    power = np.zeros(len(a) + 1)
    i = j = 1
    last = len(a) - 1
    while True:
        while left_a[i] <= 0.0 and i < last:
            i += 1
        while left_b[j] <= 0.0 and j < last:
            j += 1
        if left_a[i] <= 0.0 or left_b[j] <= 0.0:
            break
        mass = min(left_a[i], left_b[j])
        left_a[i] -= mass
        left_b[j] -= mass
        x = (1.0 - t) * np.log(i) + t * np.log(j)
        low, high = min(i, j), max(i, j)
        k = int(min(max(np.floor(np.exp(x)), low), high))
        while k > low and np.log(k) > x:
            k -= 1
        while k < high and np.log(k + 1) <= x:
            k += 1
        upper = 0.0 if k >= high else min(max((x - np.log(k)) / (np.log(k + 1) - np.log(k)), 0.0), 1.0)
        power[k] += mass * (1.0 - upper)
        power[k + 1] += mass * upper
    level = (1.0 - t) * np.sqrt(energy_a) + t * np.sqrt(energy_b)
    return level * np.sqrt(power[: len(a)])


def model(way: str, place: int) -> np.ndarray:
    """Sizes of the partials at a place of the table."""
    return model_at(way, place / (PLACES - 1))


def model_at(way: str, share: float) -> np.ndarray:
    """Sizes of the partials at a position from 0 to 1."""
    keys = key_frames()
    position = 3.0 * share
    span = min(int(position), 2)
    t = position - span
    if t <= 0.0:
        return np.abs(keys[span])
    return travel(keys[span], keys[span + 1], t) if way == "travel" else fade(keys[span], keys[span + 1], t)


# ── the measurement ──────────────────────────────────────────────────

def partials_at(signal: np.ndarray, sr: int, start_s: float, end_s: float, hz: float, count: int) -> np.ndarray:
    """Sizes of the first `count` partials of a tone of `hz` in a piece of a recording."""
    piece = np.asarray(signal[int(start_s * sr): int(end_s * sr)], dtype=np.float64)
    if len(piece) < int(0.05 * sr):
        return np.zeros(count + 1)
    window = np.hanning(len(piece))
    n = np.arange(len(piece))
    sizes = np.zeros(count + 1)
    for k in range(1, count + 1):
        sizes[k] = 2.0 * abs(np.sum(window * piece * np.exp(-2j * np.pi * k * hz * n / sr))) / np.sum(window)
    return sizes


def planned(places: int) -> list[float]:
    """Where the places begin when each control arrives at once."""
    return [LEAD_S + place * PLACE_S for place in range(places)]


def recorded_s(places: int) -> float:
    """How long a recording runs: each place, and the longest wait for each."""
    return LEAD_S + places * (PLACE_S + ARRIVES_S) + 0.2


def places_of(recording: str, events: dict | None, places: int, seconds: float, clock: list[float] | None = None) -> list[float]:
    """Where the places begin in the recording: the frame at which the engine ended key `place`.
    A place lasts until the end of key `places` + the next one, sent before the control moves on: through the
    window the mark of a place comes after the engine was asked, by then the next move may be nearer than 400 ms.
    By the `clock` of the suite for a take that is no recording of the engine's (take_events.fetch gives None).
    A place without its marks, one whose control took longer than ARRIVES_S, or one too short for its window
    before the next move is no measurement (TakeTimingError)."""
    if events is None:
        print(f"    {recording}: places by the clock of the suite (no recording of the engine's)")
        return clock if clock is not None else planned(places)
    if events.get("dropped"):
        raise take_events.TakeTimingError(f"{recording}: the engine dropped {events['dropped']} note event(s)")
    sr = float(events["sample_rate"])
    ended = {}
    for event in events["events"]:
        if event["kind"] == "note_off":
            ended.setdefault(int(event["note"]), event["frame"] / sr)
    missing = [place for place in range(places) if place not in ended or places + place not in ended]
    if missing:
        raise take_events.TakeTimingError(f"{recording}: the recording does not hold the marks of places {missing}")
    starts = [ended[place] for place in range(places)]
    arrived = [ended[place] - ended[places + place] for place in range(places)]
    lasts = [end - start for start, end in zip(starts, [*(ended[places + place] for place in range(1, places)), seconds])]
    print(f"    {recording}: ms until the engine held each place: {' '.join(f'{1000 * s:.0f}' for s in arrived)}")
    print(f"    {recording}: ms each place lasted from there:     {' '.join(f'{1000 * s:.0f}' for s in lasts)}", flush=True)
    for place in range(places):
        if arrived[place] > ARRIVES_S:
            raise take_events.TakeTimingError(f"{recording}: the engine held place {place} only after {1000 * arrived[place]:.0f} ms, "
                                              f"{1000 * ARRIVES_S:.0f} ms are allowed")
        if lasts[place] < WINDOW[1]:
            raise take_events.TakeTimingError(f"{recording}: place {place} lasts {1000 * lasts[place]:.0f} ms, "
                                              f"its window ends after {1000 * WINDOW[1]:.0f} ms")
    return starts


def measure(signal: np.ndarray, sr: int, hz: float, starts: list[float]) -> np.ndarray:
    """Partials at every place: rows are places, columns partials 0 .. PARTIALS."""
    return np.array([partials_at(signal, sr, start + WINDOW[0], start + WINDOW[1], hz, PARTIALS) for start in starts])


def line_between_keys(levels: np.ndarray) -> np.ndarray:
    """The straight line from the level at each key frame to the level at the next."""
    line = np.zeros(PLACES)
    for a, b in zip(KEY_PLACES[:-1], KEY_PLACES[1:]):
        for place in range(a, b + 1):
            t = (place - a) / (b - a)
            line[place] = (1.0 - t) * levels[a] + t * levels[b]
    return line


def level_score(off_db: float, steps: tuple[float, float, float]) -> int:
    return 10 if off_db <= steps[0] else 9 if off_db <= steps[1] else 8 if off_db <= steps[2] else 5 if off_db <= 3.0 else 0


def spectrum_score(off: float) -> int:
    return 10 if off <= 0.03 else 9 if off <= 0.05 else 8 if off <= 0.08 else 5 if off <= 0.2 else 0


def judge_way(way: str, signal: np.ndarray, sr: int, hz: float, starts: list[float] | None = None) -> list[dict]:
    measured = measure(signal, sr, hz, starts or planned(PLACES))
    levels = np.sqrt(np.sum(measured ** 2, axis=1))
    title = "Fade" if way == "fade" else "Travel"
    if levels.min() <= 1e-6:
        return [{"name": f"{title}-{part}", "gate": "quality", "objective_score": 0, "passed": False, "detail": "no sound at one of the places"}
                for part in ("Level", "Spectrum")]
    line = line_between_keys(levels)
    off_db = np.abs(20.0 * np.log10(levels / line))
    worst = int(np.argmax(off_db))
    # Fading, the level sags by 0.5 dB between two key frames that lie on
    # one another; travelling it is the line.
    score = level_score(float(off_db[worst]), (0.7, 1.0, 1.5) if way == "fade" else (0.3, 0.5, 1.0))
    detail = f"level off the straight line between key frames by {off_db[worst]:.2f} dB at most (place {worst})"
    if way == "fade":
        weakest = min(measured[place][1] for place in KEY_PLACES)
        lowest = float(measured[:, 1].min() / weakest)
        detail += f"; fundamental at least {lowest:.2f} of the weakest key frame's"
        if lowest < 0.95:
            score = 0
    results = [{"name": f"{title}-Level", "gate": "quality", "objective_score": score, "passed": score >= TARGET, "detail": detail,
                "level_off_db": float(off_db[worst])}]

    # The shape of the spectrum at every place against the model, each brought to its own level.
    off = 0.0
    off_place = 0
    for place in range(PLACES):
        expected = model(way, place)[: PARTIALS + 1]
        expected = expected / np.sqrt(np.sum(expected ** 2))
        got = measured[place] / levels[place]
        distance = float(np.abs(got - expected).max())
        if distance > off:
            off, off_place = distance, place
    score = spectrum_score(off)
    results.append({"name": f"{title}-Spectrum", "gate": "quality", "objective_score": score, "passed": score >= TARGET,
                    "detail": f"first {PARTIALS} partials off the {'crossfade' if way == 'fade' else 'transport'} of the key frames by "
                              f"{100 * off:.1f} % of the level at most (place {off_place})",
                    "spectrum_off": off})
    return results


def user_model(place: int) -> np.ndarray:
    """Sizes of the partials of the user's table at a place between its two key frames."""
    a = np.zeros(TABLE_PARTIALS + 1)
    b = np.zeros(TABLE_PARTIALS + 1)
    a[USER_KEYS[0][0]] = USER_KEYS[0][1]
    b[USER_KEYS[1][0]] = USER_KEYS[1][1]
    t = place / (USER_PLACES - 1)
    return np.abs(a) if t <= 0.0 else np.abs(b) if t >= 1.0 else travel(a, b, t)


def judge_user(signal: np.ndarray, sr: int, hz: float, starts: list[float] | None = None) -> dict:
    result = {"name": "User-Travel", "gate": "quality"}
    measured = measure(signal, sr, hz, starts or planned(USER_PLACES))
    levels = np.sqrt(np.sum(measured ** 2, axis=1))
    if levels.min() <= 1e-6:
        return {**result, "objective_score": 0, "passed": False, "detail": "no sound at one of the places"}
    # Shape at every place against the model, and the level against the straight line between the key frames.
    off, off_place = 0.0, 0
    for place in range(USER_PLACES):
        expected = user_model(place)[: PARTIALS + 1]
        distance = float(np.abs(measured[place] / levels[place] - expected / np.sqrt(np.sum(expected ** 2))).max())
        if distance > off:
            off, off_place = distance, place
    t = np.arange(USER_PLACES) / (USER_PLACES - 1)
    line = (1.0 - t) * levels[0] + t * levels[-1]
    level_off = float(np.abs(20.0 * np.log10(levels / line)).max())
    ends = float(20.0 * np.log10(levels[-1] / levels[0]))
    asked = float(20.0 * np.log10(USER_KEYS[1][1] / USER_KEYS[0][1]))
    score = min(spectrum_score(off), level_score(level_off, (0.3, 0.5, 1.0)), level_score(abs(ends - asked), (0.3, 0.5, 1.0)))
    return {**result, "objective_score": score, "passed": score >= TARGET, "spectrum_off": off,
            "detail": f"the user's key frames: partials off the transport between them by {100 * off:.1f} % of the level at most (place {off_place}), "
                      f"level off the straight line by {level_off:.2f} dB, second key frame {ends:.2f} dB against the first ({asked:.2f} asked)"}


def note_hz(note: int) -> float:
    return 440.0 * 2.0 ** ((note - 69) / 12.0)


def judge(load) -> list[dict]:
    results = []
    for way, recording in RECORDINGS.items():
        loaded = load(recording)
        if loaded is None or recording in _UNKNOWN:
            title = "Fade" if way == "fade" else "Travel"
            results += [{"name": f"{title}-{part}", "gate": "quality", "objective_score": 0, "passed": False,
                         "detail": _UNKNOWN.get(recording, "no recording")}
                        for part in ("Level", "Spectrum")]
            continue
        left, right, sr = loaded
        results += judge_way(way, 0.5 * (np.asarray(left, dtype=np.float64) + np.asarray(right, dtype=np.float64)), sr, note_hz(NOTE),
                             _STARTS.get(recording))
    loaded = load(USER_RECORDING)
    if loaded is None or USER_RECORDING in _UNKNOWN:
        results.append({"name": "User-Travel", "gate": "quality", "objective_score": 0, "passed": False,
                        "detail": _UNKNOWN.get(USER_RECORDING, "no recording")})
    else:
        left, right, sr = loaded
        results.append(judge_user(0.5 * (np.asarray(left, dtype=np.float64) + np.asarray(right, dtype=np.float64)), sr, note_hz(NOTE),
                                  _STARTS.get(USER_RECORDING)))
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


def record_places(adapter: TransportAdapter, recording: str, places: int) -> tuple:
    """One held note, the frame position through `places` places, each marked by the ends of two keys that never sound:
    `places` + its number before the control moves there, its number once the engine holds the value. The control
    moves on PLACE_S after that."""
    adapter.note_on(NOTE, 100)
    time.sleep(0.3)
    box: dict = {}
    seconds = recorded_s(places)
    recorder = threading.Thread(target=lambda: box.update(path=record_raw(adapter.ws_send, recording, seconds)))
    started = time.time()
    recorder.start()
    moves_at = started + LEAD_S
    clock = []
    for place in range(places):
        time.sleep(max(0.0, moves_at - time.time()))
        adapter.ws_send(json.dumps({"cmd": "note_off", "id": places + place}))
        adapter.set_param(PARAM_FRAME, place / (places - 1))
        # A mark of the measurement, nothing a player does: past the window also on its path, so not
        # before the engine holds what the control sent. Without that there is no mark.
        if adapter.engine_holds(PARAM_FRAME, place / (places - 1), near=0.5 / (places - 1)):
            adapter.ws_send(json.dumps({"cmd": "note_off", "id": place}))
        clock.append(time.time() - started)
        moves_at = time.time() + PLACE_S
    recorder.join()
    adapter.note_off(NOTE)
    time.sleep(0.3)
    left, right, sr = load_capture(box["path"])
    events = take_events.fetch(capture.get_run_id(recording), capture.WAV_DIR, recording)
    try:
        _STARTS[recording] = places_of(recording, events, places, len(left) / sr, clock)
    except take_events.TakeTimingError as error:
        _UNKNOWN[recording] = f"NOT MEASURED: {error}"
        print(f"    {_UNKNOWN[recording]}", flush=True)
    return left, right, sr


def run_wt_morph_suite(adapter: TransportAdapter, calibration: dict) -> list[dict]:
    """Run the tests of the two ways through the factory wavetable."""
    fixture = adapter.fixture
    _RECORDING_MAP.clear()
    _STARTS.clear()
    _UNKNOWN.clear()
    _RECORDING_MAP.update({"Fade-Level": [RECORDINGS["fade"]], "Fade-Spectrum": [RECORDINGS["fade"]],
                           "Travel-Level": [RECORDINGS["travel"]], "Travel-Spectrum": [RECORDINGS["travel"]],
                           "User-Travel": [USER_RECORDING]})
    captures: dict[str, tuple] = {}

    def sp(param_id, value):
        adapter.set_param(param_id, value)

    adapter.reset()
    sp(fixture.get("osc_engine", 10), WAVETABLE)
    sp(fixture.get("osc_level", 13), 1.0)
    sp(28, 1.0)  # filter_bypass: the plain oscillator
    sp(fixture.get("env_attack", 40), 0.005)
    sp(fixture.get("env_sustain", 42), 1.0)
    sp(fixture.get("master_volume", 5), 0.5)

    for number, (way, recording) in enumerate(RECORDINGS.items(), start=1):
        print(f"\n  [{number}/{len(RECORDINGS)}] {way}: one note, the frame position through {PLACES} places...")
        sp(PARAM_WAY, 1.0 if way == "travel" else 0.0)
        sp(PARAM_FRAME, 0.0)
        time.sleep(0.1)
        captures[recording] = record_places(adapter, recording, PLACES)

    # The user's own key frames: the first partial alone, the fourth alone.
    print(f"\n  [3/3] user: two key frames set by their parameters, the frame position through {USER_PLACES} places...")
    for key in range(4):
        for n in range(USER_HARMONICS):
            sp(USER_BASE + key * USER_HARMONICS + n, 0.0)
    for key, (partial, size) in enumerate(USER_KEYS):
        sp(USER_BASE + key * USER_HARMONICS + partial - 1, size)
    sp(PARAM_USER_KEYS, 2.0)
    sp(PARAM_TABLE, 1.0)
    sp(PARAM_WAY, 1.0)
    sp(PARAM_FRAME, 0.0)
    time.sleep(0.5)  # the table is built off the audio thread
    captures[USER_RECORDING] = record_places(adapter, USER_RECORDING, USER_PLACES)
    # Back to what a new engine holds: the factory table, a sine and a saw of eight partials as the user's.
    sp(PARAM_TABLE, 0.0)
    for key in range(2):
        for n in range(USER_HARMONICS):
            sp(USER_BASE + key * USER_HARMONICS + n, (1.0 if n == 0 else 0.0) if key == 0 else (1.0 / (n + 1) if n < 8 else 0.0))

    sp(PARAM_WAY, 0.0)
    sp(PARAM_FRAME, 0.0)
    adapter.reset()

    results = judge(lambda recording: captures.get(recording))
    for result in results:
        print(f"    {result['name']:<16} {result['objective_score']:>4}  {result['detail']}")
    passed = sum(1 for result in results if result["passed"])
    print(f"\n  ═══ WAVETABLE MORPH: {passed}/{len(results)} passed ═══")
    return results
