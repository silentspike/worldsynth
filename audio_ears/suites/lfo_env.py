"""LFO & Envelope test suite.

  1-ADSR         the envelope of a note against the envelope its four controls describe
  2-Retrigger    the same note twice sounds the same
  3-Smoothness   an LFO that moves the cutoff leaves no steps in the sound
  4-RapidRetrig  notes struck in quick succession begin and end without a jump
  5-StepLFO      a step LFO on the cutoff sounds in its steps, in their order (#527)
  6-Random       the smooth random wave goes from value to value, it does not step

Three of these used to measure something else. The ADSR test took the
spread of the samples of a saw for the steadiness of its sustain (it is
0.58 of their mean for any saw and the limit was 0.5: failed in every run).
The smoothness test swept the cutoff by hand and recorded afterwards. The
retrigger test struck its notes and recorded the silence after them.
"""
import threading
import time
import numpy as np
from ..core.capture import record_and_load, SAMPLE_RATE
from ..core.transport import TransportAdapter
from ..analyzers.objective import rms_db, swept_without_step, step_score

SINE = 0
SAW = 1

# The step LFO of 5-StepLFO (#527): eight steps out of order, at least 0.1
# apart, so that no smooth LFO can follow them; half a cycle a second, a
# quarter of a second a step. The LFO moves the cutoff by 0.65 octaves
# either way (engine.zig, the LFO without a slot of the matrix).
STEP_LEVELS = (0.0, 1.0, 0.3, 0.7, 0.45, 0.85, 0.15, 0.6)
STEP_RATE_HZ = 0.5
STEP_RECORD_S = 5.5
STEP_RECORDING = "lfo_step_seq"
STEP_NAME = "5-StepLFO"
STEP_NOTE = 45  # A2, 110 Hz: harmonics far above the cutoff
# Plateaus: the share of the variance of the brightness the steps explain.
# Order: the rank correlation of the brightness of the steps with their values.
STEP_PASS = {"eta2": 0.95, "rho": 0.97}
STEP_TOP = {"eta2": 0.97, "rho": 0.99}

# The smooth random wave of 6-Random: two new values a second on the cutoff,
# eleven of them in the recording.
RANDOM_WAVE = 7
RANDOM_RATE_HZ = 2.0
RANDOM_RECORD_S = 5.5
RANDOM_RECORDING = "lfo_smooth_random"
RANDOM_NAME = "6-Random"
# The share of the variance of the brightness that a way on 3p^2 - 2p^3
# between free values explains (`explained_by`). In a model of the saw under
# a four-pole low pass it is over 99.9 % for this wave and at most 94 % for
# the same values held in steps. A straight way reaches 99.5 %, so the three
# shapes are also held against each other.
RANDOM_PASS = 0.95
RANDOM_TOP = 0.97
# The full stroke of the LFO moves the brightness by 0.34 octaves there;
# eleven even random values span less than this one time in 20,000.
RANDOM_SWING_OCT = 0.1

_RECORDING_MAP: dict[str, list[str]] = {}


def get_result_recording_map() -> dict[str, list[str]]:
    return dict(_RECORDING_MAP)


def get_judged_recordings() -> dict[str, list[str]]:
    """What each test is judged on; the loopback judges the last alone."""
    return {"1-ADSR": ["env_adsr"], "2-Retrigger": ["env_retrig_1", "env_retrig_2"], "3-Smoothness": ["mod_zipper"],
            "4-RapidRetrig": ["env_rapid_retrig"], STEP_NAME: [STEP_RECORDING]}


# Frames of the brightness: 50 ms resolve the harmonics of 110 Hz (a Hann
# window of 20 ms is 100 Hz wide: neighbouring harmonics ran into each
# other and the centroid wandered with the phase, 14 % of the spread).
TRACK_FRAME_S = 0.05


def brightness_track(signal: np.ndarray, sr: int, frame_s: float = TRACK_FRAME_S, hop_s: float = 0.005) -> tuple[np.ndarray, np.ndarray]:
    """The spectral centroid in octaves (log2 Hz) frame by frame, and the
    time of each frame's middle. Silent frames are left out."""
    x = np.asarray(signal, dtype=np.float64)
    n = int(frame_s * sr)
    hop = int(hop_s * sr)
    if x.size < n:
        return np.zeros(0), np.zeros(0)
    frames = np.lib.stride_tricks.sliding_window_view(x, n)[::hop]
    power = np.abs(np.fft.rfft(frames * np.hanning(n), axis=1)) ** 2
    freqs = np.fft.rfftfreq(n, 1.0 / sr)
    total = power.sum(axis=1)
    centroid = (power * freqs).sum(axis=1) / np.maximum(total, 1e-30)
    times = (np.arange(len(frames)) * hop + n / 2) / sr
    keep = total > 1e-9 * max(float(total.max()), 1e-30)
    return times[keep], np.log2(np.maximum(centroid[keep], 1.0))


def _ranks(values: np.ndarray) -> np.ndarray:
    return np.argsort(np.argsort(values)).astype(np.float64)


def follows_steps(times: np.ndarray, track: np.ndarray, levels, rate_hz: float, settle_s: float = 0.03) -> dict:
    """How far the brightness stands in plateaus a step long (eta2) and
    follows the order of the steps (rho). The phase of the LFO is not
    known: it is searched within a step, and the steps' rotation after."""
    levels = np.asarray(levels, dtype=np.float64)
    count = len(levels)
    step_s = 1.0 / (rate_hz * count)
    best = None
    for phase in np.arange(0.0, step_s, 0.005):
        pos = ((times + phase) % (count * step_s)) / step_s
        index = np.floor(pos).astype(int) % count
        into = (pos - np.floor(pos)) * step_s
        # Frames wholly inside a step, and after the filter followed it.
        inside = (into >= settle_s + TRACK_FRAME_S / 2) & (into <= step_s - TRACK_FRAME_S / 2)
        t, k = track[inside], index[inside]
        if t.size == 0 or any(not np.any(k == j) for j in range(count)):
            continue
        means = np.array([t[k == j].mean() for j in range(count)])
        within = sum(float(((t[k == j] - means[j]) ** 2).sum()) for j in range(count))
        spread = float(((t - t.mean()) ** 2).sum())
        eta2 = 1.0 - within / spread if spread > 0 else 0.0
        if best is None or eta2 > best["eta2"]:
            best = {"eta2": eta2, "phase": float(phase), "means": means}
    if best is None:
        return {"eta2": 0.0, "rho": 0.0, "means": np.zeros(count), "swing_oct": 0.0}
    want = _ranks(levels)
    rho = max(float(np.corrcoef(_ranks(np.roll(best["means"], r)), want)[0, 1]) for r in range(count))
    return {**best, "rho": rho, "swing_oct": float(best["means"].max() - best["means"].min())}


def judge_steps(signal: np.ndarray, sr: int, skip_s: float = 0.3) -> dict:
    """5-StepLFO on a recording: plateaus in the order of the steps."""
    x = np.asarray(signal, dtype=np.float64)[int(skip_s * sr):]
    if x.size == 0 or float(np.abs(x).max()) < 1e-4:
        return {"name": STEP_NAME, "gate": "quality", "objective_score": 0, "passed": False, "detail": "no sound"}
    times, track = brightness_track(x, sr)
    f = follows_steps(times, track, STEP_LEVELS, STEP_RATE_HZ)
    ok = f["eta2"] >= STEP_PASS["eta2"] and f["rho"] >= STEP_PASS["rho"] and f["swing_oct"] >= 0.2
    top = ok and f["eta2"] >= STEP_TOP["eta2"] and f["rho"] >= STEP_TOP["rho"]
    # A quality test: the loopback is judged as the capture is (Gate D).
    return {"name": STEP_NAME, "gate": "quality", "objective_score": 10 if top else 9 if ok else 3, "passed": ok,
            "detail": f"{len(STEP_LEVELS)} steps at {STEP_RATE_HZ} Hz on the cutoff under a 110 Hz saw: "
                      f"plateaus explain {100 * f['eta2']:.1f} % of the brightness (pass >= {100 * STEP_PASS['eta2']:.0f} %), "
                      f"rank order of the steps rho {f['rho']:.3f} (pass >= {STEP_PASS['rho']}), "
                      f"brightness spans {f['swing_oct']:.2f} octaves"}


def score_ur22_semantic(results: list[dict], calibration: dict) -> None:
    """5-StepLFO on the loopback as on the capture; the lower score stands."""
    from ..core.capture import load_ur22_segment
    loaded = load_ur22_segment(STEP_RECORDING, calibration=calibration)
    for result in results:
        if result.get("name") != STEP_NAME:
            continue
        if loaded is None:
            result["ur22_score"] = 0.0
            result["ur22_detail"] = "no loopback recording"
            result["ur22_semantic"] = True
            continue
        left, right, sr = loaded
        judged = judge_steps(0.5 * (np.asarray(left, dtype=np.float64) + np.asarray(right, dtype=np.float64)), sr)
        score = float(judged["objective_score"])
        verify = result.get("ur22_verify_score")
        if verify is not None:
            score = min(score, float(verify))
        result["ur22_score"] = round(score, 1)
        result["ur22_detail"] = judged["detail"]
        result["ur22_semantic"] = True
# The envelope of the engine (src/dsp/envelope.zig): the attack rises in a
# straight line, decay and release fall as exp(-5 t / time), 60 dB... 43 dB
# down after their time.
FALL = 5.0


def envelope_of(signal: np.ndarray, sr: int) -> np.ndarray:
    """The level of a sine sample by sample (magnitude of the analytic signal, smoothed over 2 ms)."""
    from scipy.signal import hilbert
    level = np.abs(hilbert(np.asarray(signal, dtype=np.float64)))
    width = max(1, int(0.002 * sr))
    return np.convolve(level, np.ones(width) / width, mode="same")


def adsr_model(t: np.ndarray, attack: float, decay: float, sustain: float, release: float, held: float) -> np.ndarray:
    """What the four controls describe for a note that begins at 0 and is let go at `held`."""
    rise = np.clip(t / attack, 0.0, 1.0)
    fall = sustain + (1.0 - sustain) * np.exp(-FALL * np.maximum(t - attack, 0.0) / decay)
    body = np.where(t < attack, rise, fall)
    at_release = float(sustain + (1.0 - sustain) * np.exp(-FALL * max(held - attack, 0.0) / decay)) if held >= attack else held / attack
    tail = at_release * np.exp(-FALL * np.maximum(t - held, 0.0) / release)
    return np.where(t < 0.0, 0.0, np.where(t < held, body, tail))


def adsr_against_model(signal: np.ndarray, sr: int, attack: float, decay: float, sustain: float, release: float,
                       held_about: float) -> dict:
    """How far the envelope of a recorded note is from the model, as a share of its peak.

    When the note began and when it was let go are known to a few hundredths
    of a second only; both are searched for (the beginning where the level
    leaves the floor, the end around `held_about`), and the model is held
    against the recording at the best of them.
    """
    level = envelope_of(signal, sr)
    peak = float(level.max())
    if peak <= 0.0:
        return {"off": 1.0, "began_s": 0.0, "held_s": 0.0}
    level = level / peak
    began = int(np.argmax(level > 0.02))
    t = (np.arange(len(level)) - began) / sr
    best = None
    for shift_ms in range(-6, 7):
        for held_ms in range(int((held_about - 0.08) * 1000), int((held_about + 0.08) * 1000), 2):
            tt = t - shift_ms / 1000.0
            model = adsr_model(tt, attack, decay, sustain, release, held_ms / 1000.0)
            # The model has its peak at 1 like the recording.
            off = float(np.abs(level - model)[began: began + int((held_ms / 1000.0 + release) * sr)].max())
            if best is None or off < best[0]:
                best = (off, began / sr + shift_ms / 1000.0, held_ms / 1000.0)
    return {"off": best[0], "began_s": best[1], "held_s": best[2]}


def adsr_times(signal: np.ndarray, sr: int, began_s: float, held_s: float, sustain: float) -> dict:
    """The four controls as the recording shows them, each by itself
    (src/dsp/envelope.zig): the attack a straight rise to the peak in its
    time; the decay and the release a fall e^-5 of the way in theirs (an
    exponential: its time constant times 5); the sustain the level held.

    The decay is fitted where it is more than 2 % of the way above the
    sustain, the release where it is above 1 % of its start (below that the
    floor of the recording bends the line).
    """
    level = envelope_of(signal, sr)
    peak = float(level.max())
    if peak <= 0.0:
        return {}
    level = level / peak
    b = int(began_s * sr)
    top = b + int(np.argmax(level[b:b + int(held_s * sr)]))
    attack = (top - b) / sr
    held_end = b + int(held_s * sr)
    plateau = level[held_end - int(0.1 * sr):held_end]
    sustain_found = float(np.median(plateau))
    out = {"attack_s": attack, "sustain": sustain_found}
    span = level[top:held_end] - sustain_found
    t = np.arange(len(span)) / sr
    ok = span > 0.02 * (1.0 - sustain_found)
    if np.count_nonzero(ok) > 10:
        slope = np.polyfit(t[ok], np.log(span[ok]), 1)[0]
        out["decay_s"] = -FALL / slope if slope < 0 else float("inf")
    tail = level[held_end:]
    start = float(level[held_end])
    t = np.arange(len(tail)) / sr
    ok = tail > 0.01 * start
    if np.count_nonzero(ok) > 10:
        slope = np.polyfit(t[ok], np.log(tail[ok]), 1)[0]
        out["release_s"] = -FALL / slope if slope < 0 else float("inf")
    return out


def time_score(found: float, wanted: float) -> int:
    """10 within 2 % of the control, 9 within 5 %, 8 within 10 %."""
    off = abs(found - wanted) / wanted
    return 10 if off <= 0.02 else 9 if off <= 0.05 else 8 if off <= 0.10 else 5


def adsr_score(off: float) -> int:
    return 10 if off <= 0.03 else 9 if off <= 0.05 else 8 if off <= 0.08 else 5 if off <= 0.2 else 0


def largest_jump(signal: np.ndarray) -> float:
    """The largest step from one sample to the next, as a share of the highest sample."""
    signal = np.asarray(signal, dtype=np.float64)
    top = float(np.abs(signal).max())
    return float(np.abs(np.diff(signal)).max() / top) if top > 0.0 else 0.0


def retrigger_shape(sig: np.ndarray, sr: int) -> dict:
    """Peak and sustain of one recorded note, in dB (5 ms RMS windows)."""
    win = max(1, int(0.005 * sr))
    n = len(sig) // win
    rms = np.sqrt(np.mean(np.square(sig[: n * win].reshape(n, win)), axis=1)) + 1e-12
    env = 20 * np.log10(rms)
    top = int(np.argmax(env))
    late = env[top + int(0.3 / 0.005): top + int(0.45 / 0.005)]
    sustain = float(np.median(late)) if len(late) else float("nan")
    return {"peak_db": float(env[top]), "sustain_db": sustain, "lift_db": float(env[top]) - sustain}


def retrigger_judged(shapes: list[dict]) -> tuple[bool, str]:
    """Both notes rise over their sustain (0.5: about 6 dB) and alike."""
    lifts = [s["lift_db"] for s in shapes]
    peaks = [s["peak_db"] for s in shapes]
    ok = all(np.isfinite(lifts)) and min(lifts) >= 4.5 and abs(peaks[0] - peaks[1]) < 1.0 \
        and abs(lifts[0] - lifts[1]) < 1.0
    detail = (f"peak over sustain {lifts[0]:.1f} and {lifts[1]:.1f} dB, "
              f"peaks {peaks[0]:.1f} and {peaks[1]:.1f} dB")
    return ok, detail


def explained_by(times: np.ndarray, track: np.ndarray, period_s: float, shape: str) -> tuple[float, np.ndarray]:
    """The share of the variance of the brightness that one free value a
    period explains, held through it ("hold", sample-and-hold) or reached
    from the one before on 3p^2 - 2p^3 ("smooth") or straight ("linear"),
    and those values. The phase of the LFO is not known: the best of 100
    places is taken, for all shapes alike."""
    spread = float(((track - track.mean()) ** 2).sum()) if track.size else 0.0
    if spread <= 0.0:
        return 0.0, np.zeros(0)
    rows = np.arange(times.size)
    best, values = -np.inf, np.zeros(0)
    for phase in np.arange(0.0, period_s, period_s / 100):
        pos = (times + phase) / period_s
        k = np.floor(pos).astype(int)
        p = pos - k
        k -= k.min()
        basis = np.zeros((times.size, int(k.max()) + 2))
        if shape == "hold":
            basis[rows, k] = 1.0
        else:
            w = p * p * (3.0 - 2.0 * p) if shape == "smooth" else p
            basis[rows, k] += 1.0 - w
            basis[rows, k + 1] += w
        found = np.linalg.lstsq(basis, track, rcond=None)[0]
        share = 1.0 - float(((track - basis @ found) ** 2).sum()) / spread
        if share > best:
            best, values = share, found
    return best, values


def explained_by_sine(times: np.ndarray, track: np.ndarray, up_to_hz: float) -> float:
    """The share of the variance of the brightness that one sine explains,
    its frequency (up to `up_to_hz`), phase and stroke free. A sine of half
    the rate turns at the values and passes for a smooth way between them;
    random values are no sine."""
    spread = float(((track - track.mean()) ** 2).sum()) if track.size else 0.0
    if spread <= 0.0:
        return 0.0
    # A tenth of the width of a line of this length.
    step = 0.1 / float(times[-1] - times[0])
    best = 0.0
    for hz in np.arange(step, up_to_hz + step, step):
        turn = 2.0 * np.pi * hz * times
        basis = np.column_stack([np.ones(times.size), np.cos(turn), np.sin(turn)])
        found = np.linalg.lstsq(basis, track, rcond=None)[0]
        best = max(best, 1.0 - float(((track - basis @ found) ** 2).sum()) / spread)
    return best


def judge_random(signal: np.ndarray, sr: int, skip_s: float = 0.0) -> dict:
    """6-Random on a recording: the brightness goes smoothly from one value
    to the next; values held in steps or joined by lines, or a sine, explain it worse."""
    x = np.asarray(signal, dtype=np.float64)[int(skip_s * sr):]
    if x.size == 0 or float(np.abs(x).max()) < 1e-4:
        return {"name": RANDOM_NAME, "gate": "quality", "objective_score": 0, "passed": False, "detail": "no sound"}
    times, track = brightness_track(x, sr)
    period = 1.0 / RANDOM_RATE_HZ
    smooth, values = explained_by(times, track, period, "smooth")
    held, _ = explained_by(times, track, period, "hold")
    straight, _ = explained_by(times, track, period, "linear")
    sine = explained_by_sine(times, track, 2.0 * RANDOM_RATE_HZ)
    swing = float(track.max() - track.min()) if track.size else 0.0
    ok = smooth >= RANDOM_PASS and smooth > max(held, straight, sine) and sine < RANDOM_PASS and swing >= RANDOM_SWING_OCT
    return {"name": RANDOM_NAME, "gate": "quality", "objective_score": 10 if ok and smooth >= RANDOM_TOP else 9 if ok else 3,
            "passed": ok,
            "detail": f"smooth random at {RANDOM_RATE_HZ} Hz on the cutoff under a 110 Hz saw: a smooth way between "
                      f"{len(values)} values explains {100 * smooth:.1f} % of the brightness (pass >= {100 * RANDOM_PASS:.0f} %), "
                      f"held in steps {100 * held:.1f} %, joined by lines {100 * straight:.1f} %, a sine {100 * sine:.1f} %, brightness spans {swing:.2f} octaves"}


def run_lfo_env_suite(adapter: TransportAdapter, calibration: dict) -> list[dict]:
    """Run LFO/Envelope sub-tests."""
    fixture = adapter.fixture
    ws_send = adapter.ws_send
    results = []

    def sp(param_id, value):
        """Send param via raw WS."""
        adapter.set_param(param_id, value)

    def setup_basic(wave=1):
        sp(fixture.get("osc_engine", 10), wave)
        sp(fixture.get("osc_level", 13), 1.0)
        sp(fixture.get("filter_cutoff", 31), 20000)
        for pid in fixture.get("fx_bypass_params", []):
            sp(pid, 0.0)
        time.sleep(0.02)

    def record_while(name: str, seconds: float, action):
        """Record while `action` runs (it is given the moment the recording was asked for).

        Through the UI the controls are set by a cursor that takes its time,
        and the first note waits for it. The recording begins when the UI has
        caught up, or the note would stand in it a second late and its
        release would lie behind its end.
        """
        adapter.flush_ui()
        box: dict = {}
        recorder = threading.Thread(target=lambda: box.update(got=record_and_load(ws_send, name, seconds)))
        started = time.time()
        recorder.start()
        action(started)
        recorder.join()
        return box["got"]

    # ── 1: The envelope against what its controls describe ───────
    _RECORDING_MAP.clear()
    print("\n  [1/6] Envelope against its controls...")
    setup_basic(SINE)
    sp(28, 1.0)  # filter_bypass: the level alone
    attack, decay, sustain, release, held = 0.1, 0.2, 0.5, 0.3, 0.7
    sp(fixture.get("env_attack", 40), attack)
    sp(fixture.get("env_decay", 41), decay)
    sp(fixture.get("env_sustain", 42), sustain)
    sp(fixture.get("env_release", 43), release)
    time.sleep(0.05)

    def strike(started):
        time.sleep(max(0.0, started + 0.3 - time.time()))
        adapter.note_on(84, 100)
        time.sleep(held)
        adapter.note_off(84)

    sig, sr = record_while("env_adsr", 1.9, strike)
    shape = adsr_against_model(sig, sr, attack, decay, sustain, release, held)
    times = adsr_times(sig, sr, shape["began_s"], shape["held_s"], sustain)
    parts = []
    scores = [adsr_score(shape["off"])]
    for key, wanted, unit in (("attack_s", attack, "s"), ("decay_s", decay, "s"), ("sustain", sustain, ""), ("release_s", release, "s")):
        found = times.get(key, float("nan"))
        part = time_score(found, wanted) if np.isfinite(found) else 0
        scores.append(part)
        parts.append(f"{key.replace('_s', '')} {found:.4g}{unit} (set {wanted:g}{unit}) {part}")
    score = min(scores)
    passed = score >= 8
    print("    " + "; ".join(parts))
    print(f"    off the envelope of its controls by {100 * shape['off']:.1f} % of the peak at most "
          f"(held for {shape['held_s']:.3f} s, begun {shape['began_s']:.2f} s into the recording; struck at 0.30) "
          f"{'PASS' if passed else 'FAIL'}")
    results.append({"name": "1-ADSR", "objective_score": score, "passed": passed,
                     "detail": f"attack {attack} s, decay {decay} s, sustain {sustain}, release {release} s: off the envelope "
                               f"they describe by {100 * shape['off']:.1f} % of the peak at most; " + "; ".join(parts)})
    sp(28, 0.0)

    # ── 2: Retrigger: the envelope starts again ─────────────────
    # Each note is recorded from before its note-on, with a sustain of 0.5:
    # an envelope that starts again shows its attack peak over the sustain
    # every time. With a sustain of 1.0 and the recordings started after the
    # note-ons, only two levels were compared, and an envelope that never
    # started again passed (#538, A13).
    print("\n  [2/6] Retrigger: the envelope starts again...")
    setup_basic(SINE)
    sp(28, 1.0)  # filter_bypass: the level alone
    sp(fixture.get("env_attack", 40), 0.01)
    sp(fixture.get("env_decay", 41), 0.1)
    sp(fixture.get("env_sustain", 42), 0.5)
    sp(fixture.get("env_release", 43), 0.05)
    time.sleep(0.02)

    def struck(_started):
        time.sleep(0.1)
        adapter.note_on(60, 100)
        time.sleep(0.6)
        adapter.note_off(60)

    shapes = []
    for name in ("env_retrig_1", "env_retrig_2"):
        sig, sr = record_while(name, 0.9, struck)
        shapes.append(retrigger_shape(sig, sr))
        time.sleep(0.2)
    ok, detail = retrigger_judged(shapes)
    print(f"    {detail} {'PASS' if ok else 'FAIL'}")
    results.append({"name": "2-Retrigger", "objective_score": 10 if ok else 3, "passed": ok,
                     "detail": detail})
    # What the cases after it start from, as before this case changed: the
    # filter in the path again (left bypassed, the LFO on the cutoff moved
    # nothing in 3 and 5), the decay and release of case 1, sustain 1.0.
    sp(28, 0.0)
    sp(fixture.get("env_decay", 41), 0.2)
    sp(fixture.get("env_sustain", 42), 1.0)
    sp(fixture.get("env_release", 43), 0.3)

    # ── 3: An LFO that moves the cutoff leaves no steps ──────────
    print("\n  [3/6] LFO on the cutoff under a held sine...")
    setup_basic(SINE)
    sp(fixture.get("env_attack", 40), 0.01)
    sp(fixture.get("env_sustain", 42), 1.0)
    sp(fixture.get("filter_cutoff", 31), 1000)
    sp(51, 6.0)  # lfo_rate, Hz
    sp(52, 1.0)  # lfo_depth: with no slot in the matrix the LFO moves the cutoff
    time.sleep(0.05)
    adapter.note_on(84, 100)  # 1047 Hz: the cutoff swings across it
    time.sleep(0.5)
    sig, sr = record_and_load(ws_send, "mod_zipper", 2.5)
    adapter.note_off(84)
    sp(52, 0.0)
    swept = swept_without_step(sig, sr)
    # That the LFO moved anything at all: the level of the sine goes up and down with the cutoff.
    level = envelope_of(sig, sr)[int(0.1 * sr): -int(0.1 * sr)]
    swing_db = float(20.0 * np.log10(level.max() / max(level.min(), 1e-9)))
    score = step_score(swept["worst"]) if swing_db >= 1.0 else 0
    ok = score >= 8
    print(f"    the level swings by {swing_db:.1f} dB; bend against the level at that moment at most "
          f"{swept['worst']:.2f} times what the sine itself does {'PASS' if ok else 'FAIL'}")
    results.append({"name": "3-Smoothness", "objective_score": score, "passed": ok,
                     "detail": f"LFO at 6 Hz on the cutoff under a 1047 Hz sine: level swings by {swing_db:.1f} dB, bend "
                               f"at most {swept['worst']:.2f} times what the sine itself does"})

    # ── 4: Notes struck in quick succession begin and end without a jump ──
    print("\n  [4/6] Rapid retrigger...")
    setup_basic(SINE)
    sp(fixture.get("filter_cutoff", 31), 20000)
    sp(fixture.get("env_attack", 40), 0.001)
    sp(fixture.get("env_release", 43), 0.001)
    time.sleep(0.05)

    def strike_fast(started):
        time.sleep(max(0.0, started + 0.2 - time.time()))
        for _ in range(10):
            adapter.note_on(60, 127)
            time.sleep(0.03)
            adapter.note_off(60)
            time.sleep(0.03)

    sig, sr = record_while("env_rapid_retrig", 1.5, strike_fast)
    jump = largest_jump(sig)
    sounded = float(np.abs(sig).max()) > 1e-3
    # A sine of 262 Hz moves by 3.4 % of its peak from one sample to the
    # next, a fade of one millisecond adds 2.1 %. A note cut off or begun
    # in mid-wave jumps by up to all of it.
    score = 0 if not sounded else 10 if jump <= 0.08 else 9 if jump <= 0.12 else 8 if jump <= 0.2 else 4
    ok = score >= 8
    print(f"    largest step from one sample to the next: {100 * jump:.1f} % of the peak {'PASS' if ok else 'FAIL'}")
    results.append({"name": "4-RapidRetrig", "objective_score": score, "passed": ok,
                     "detail": f"ten notes of 30 ms with 1 ms attack and release: largest step between two samples "
                               f"{100 * jump:.1f} % of the peak (a sine of this pitch alone: 3.4 %)"})

    # ── 5: A step LFO on the cutoff sounds in its steps (#527) ──
    print(f"\n  [5/6] Step LFO on the cutoff, {len(STEP_LEVELS)} steps...")
    _RECORDING_MAP[STEP_NAME] = [STEP_RECORDING]
    setup_basic(SAW)
    sp(fixture.get("env_attack", 40), 0.01)
    sp(fixture.get("env_sustain", 42), 1.0)
    sp(fixture.get("filter_cutoff", 31), 800)
    # Through the UI: the drawer of the steps (it sets the LFO to steps),
    # the count, then each cell pressed at the height of its value.
    adapter.open_ui("tab-lfo-step")
    adapter.open_ui(f"btn-step-count-{len(STEP_LEVELS)}")
    sp(50, 5)  # lfo_waveform: step sequencer
    sp(60, len(STEP_LEVELS))  # lfo_step_count
    for i, level in enumerate(STEP_LEVELS):
        sp(300 + i, level)
    sp(51, STEP_RATE_HZ)  # lfo_rate, Hz
    sp(52, 1.0)  # lfo_depth: with no slot in the matrix the LFO moves the cutoff
    adapter.flush_ui()
    time.sleep(0.05)
    adapter.note_on(STEP_NOTE, 100)
    time.sleep(0.3)
    sig, sr = record_and_load(ws_send, STEP_RECORDING, STEP_RECORD_S)
    adapter.note_off(STEP_NOTE)
    sp(52, 0.0)
    sp(50, 0)
    result = judge_steps(sig, sr, skip_s=0.0)
    print(f"    {result['detail']} {'PASS' if result['passed'] else 'FAIL'}")
    results.append(result)

    # ── 6: The smooth random wave goes from value to value ──────
    print(f"\n  [6/6] Smooth random LFO on the cutoff, {RANDOM_RATE_HZ} values a second...")
    _RECORDING_MAP[RANDOM_NAME] = [RANDOM_RECORDING]
    sp(50, RANDOM_WAVE)
    sp(51, RANDOM_RATE_HZ)
    sp(52, 1.0)
    adapter.flush_ui()
    # Its first period still starts at the value before the wave was chosen.
    time.sleep(1.0 / RANDOM_RATE_HZ)
    adapter.note_on(STEP_NOTE, 100)
    time.sleep(0.3)
    sig, sr = record_and_load(ws_send, RANDOM_RECORDING, RANDOM_RECORD_S)
    adapter.note_off(STEP_NOTE)
    sp(52, 0.0)
    sp(50, 0)
    result = judge_random(sig, sr)
    print(f"    {result['detail']} {'PASS' if result['passed'] else 'FAIL'}")
    results.append(result)

    total = sum(r["objective_score"] for r in results)
    max_s = len(results) * 10
    print(f"\n  LFO/Env Suite: {total:.1f}/{max_s} ({total/max(1,max_s)*100:.0f}%)")
    return results
