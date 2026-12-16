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
from ..core.loop_verdicts import judge_copies
from ..core.transport import TransportAdapter
from ..core.reading import TARGET
from ..analyzers.objective import swept_without_step, step_score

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

def get_result_recording_map() -> dict[str, list[str]]:
    return {name: list(takes) for name, takes in RECORDINGS.items()}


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


# What the notes of 1-ADSR are set to: attack, decay, sustain, release, and
# how long the note is held.
ADSR = {"attack": 0.1, "decay": 0.2, "sustain": 0.5, "release": 0.3}
ADSR_HELD_S = 0.7


def judge_adsr(takes) -> dict:
    """1-ADSR on a recording or its copy: the envelope its four controls describe."""
    sig, sr = takes[0]
    shape = adsr_against_model(sig, sr, **ADSR, held_about=ADSR_HELD_S)
    times = adsr_times(sig, sr, shape["began_s"], shape["held_s"], ADSR["sustain"])
    parts = []
    scores = [adsr_score(shape["off"])]
    for key, control, unit in (("attack_s", "attack", "s"), ("decay_s", "decay", "s"), ("sustain", "sustain", ""), ("release_s", "release", "s")):
        wanted = ADSR[control]
        found = times.get(key, float("nan"))
        part = time_score(found, wanted) if np.isfinite(found) else 0
        scores.append(part)
        parts.append(f"{control} {found:.4g}{unit} (set {wanted:g}{unit}) {part}")
    return {"name": "1-ADSR", "objective_score": min(scores), "passed": min(scores) >= TARGET,
            "detail": f"attack {ADSR['attack']} s, decay {ADSR['decay']} s, sustain {ADSR['sustain']}, release {ADSR['release']} s: "
                      f"off the envelope they describe by {100 * shape['off']:.1f} % of the peak at most "
                      f"(held for {shape['held_s']:.3f} s, begun {shape['began_s']:.2f} s into the recording); " + "; ".join(parts)}


def judge_retrigger(takes) -> dict:
    """2-Retrigger: both notes show their attack over the sustain, and alike."""
    ok, detail = retrigger_judged([retrigger_shape(sig, sr) for sig, sr in takes])
    return {"name": "2-Retrigger", "objective_score": 10 if ok else 3, "passed": ok, "detail": detail}


# The bend between samples cannot be read from a copy: its second difference
# lifts the loop's floor over the sine's own. But above 3 kHz the held sine
# has only its partials, which are taken out, and a step has much, so the
# copy is read there. A step of the
# level at a crest bends by its height, the sine of 1047 Hz by 0.0188 of its
# level at every crest: `step_score`'s times are heights of a step. (At
# 523 Hz it is a quarter of that, and what gives a 9 would lie under the
# loop's floor: every sine that is judged this way is one of 1047 Hz.)
HELD_NOTE = 84
STEPS_OVER_HZ = 3000.0
SINE_BEND = (2.0 * np.pi * 1046.5 / SAMPLE_RATE) ** 2
# The recording has no such floor. Where a test asks for it (`as_at_hz`), a
# step there may be no higher than under a sine of that lower pitch, whose
# own bend is smaller by the square of the ratio: 0.02 dB for a 9 at 523 Hz,
# where the copy allows 0.08.
A_LOWER_SINE_HZ = 523.25
# A filter near its resonance gives the sine partials. Left in, a third one
# 45 dB down would read as a step of 0.08 dB. The notches are as narrow as
# this many periods of the sine make them: one 30 dB down reads as 0.006 dB
# then, and as 0.025 where an LFO of 20 Hz moves it up and down.
NOTCH_PERIODS = 13
# What is left of a step of 1 at its highest, above 3 kHz and beside the
# partials (over 3 kHz alone 0.49 to 0.55 by the measured response of the
# loop, of which the notches leave 84 %); the same wherever the copy's
# samples fall.
STEP_LEAVES = 0.42
# Read only where the sine stands no further under its loudest than this: at
# -32 dBFS the loop's own floor of -96 dBFS reads as a step of 0.065 dB,
# four fifths of what still gives a 9.
STEPS_DOWN_TO_DB = 12.0


def beside_the_partials(sr: int) -> np.ndarray:
    """A filter that passes what lies above STEPS_OVER_HZ and between the partials of the sine of 1047 Hz."""
    from scipy.signal import firwin
    half = int(round(0.5 * NOTCH_PERIODS * sr / 1046.5))
    t = np.arange(-half, half + 1) / sr
    window = np.hanning(2 * half + 3)[1:-1]
    partials = np.arange(int(STEPS_OVER_HZ / 1046.5) + 1, int(0.5 * sr / 1046.5) + 1)
    notches = -2.0 * np.cos(2.0 * np.pi * 1046.5 * np.outer(partials, t)).sum(axis=0) * window / window.sum()
    notches[half] += 1.0
    return np.convolve(firwin(255, STEPS_OVER_HZ, fs=sr, pass_zero=False), notches)


def step_in_copy(signal: np.ndarray, sr: int) -> tuple[float, float]:
    """The highest step of the level under a held sine, as a share of the
    level at that moment, and the share of the recording that could be read."""
    from scipy.signal import fftconvolve, hilbert, resample_poly
    signal = np.asarray(signal, dtype=np.float64)
    edge = int(0.02 * sr)
    passes = beside_the_partials(sr)
    level = np.abs(hilbert(signal))
    over = resample_poly(fftconvolve(signal, passes, mode="same"), 4, 1)
    over = np.abs(over[: 4 * len(signal)]).reshape(-1, 4).max(axis=1)
    level, over = level[edge:-edge], over[edge:-edge]
    loud = level > level.max() * 10.0 ** (-STEPS_DOWN_TO_DB / 20.0)
    if not np.any(loud):
        return float("inf"), 0.0
    return float((over[loud] / level[loud]).max() / STEP_LEAVES), float(np.mean(loud))


def judge_smooth(takes, name: str, what: str, copy: bool = False, moves_db: float = 1.0, beside_s: float | None = None,
                 as_at_hz: float = 1046.5) -> dict:
    """A control moves the level of a held sine of 1047 Hz, by `moves_db` at least: no bend sharper than the sine's own.

    `beside_s` as in `swept_without_step`; the copy is held against its level at that moment anyway.
    `as_at_hz`: the recording may step no higher than a sine of that pitch would allow.
    """
    sig, sr = takes[0]
    # A tenth of a second at either end is left out.
    if len(sig) < int(0.25 * sr):
        return {"name": name, "objective_score": 0, "passed": False, "detail": f"{what}: {len(sig) / sr:.2f} s are too short to read, not measured"}
    if copy:
        step, share = step_in_copy(sig, sr)
        if share <= 0.0:
            return {"name": name, "objective_score": 0, "passed": False, "detail": f"{what}: nothing of the copy could be read, not measured"}
        worst = 1.0 + step / SINE_BEND
        read = (f"the highest step of the level {20.0 * np.log10(1.0 + step):.2f} dB, read in {100 * share:.0f} % of the recording "
                f"(where it is more than {STEPS_DOWN_TO_DB:.0f} dB under its loudest the loop's floor hides a step: judged in the capture alone)")
    else:
        swept = swept_without_step(sig, sr, beside_s=beside_s)
        over = max(swept["worst"] - 1.0, 0.0)
        worst = 1.0 + over * (1046.5 / as_at_hz) ** 2
        read = (f"bend at most {swept['worst']:.2f} times what the sine itself does (at {swept['at_s']:.2f} s), "
                f"a step of {20.0 * np.log10(1.0 + over * SINE_BEND):.3f} dB; {worst:.2f} times that of a sine at {as_at_hz:.0f} Hz")
    # That the control moved anything at all: a dead one leaves no steps either.
    level = envelope_of(sig, sr)[int(0.1 * sr): -int(0.1 * sr)]
    swing_db = float(20.0 * np.log10(max(level.max(), 1e-9) / max(level.min(), 1e-9)))
    score = step_score(worst) if swing_db >= moves_db else 0
    return {"name": name, "objective_score": score, "passed": score >= TARGET,
            "detail": f"{what}: level swings by {swing_db:.1f} dB, {read}"}


# A jump between two samples of the engine reads less in the copy, whose
# converters end at 20 kHz: 0.59 to 0.79 of it, by where the copy's samples
# fall (from the measured response of the loop). Read between the samples
# it is the 0.79 wherever they fall. What the sine itself moves stays.
COPY_OF_A_JUMP = 0.79
SINE_ALONE = 0.034


RAPID_HZ = 261.6256  # key 60
RAPID_FADE_S = 0.001
FADE_CURVE = 5.0  # the curve the release controls stand at (CURVE_C, src/dsp/mod_envelope.zig)


def fade_out(seconds: np.ndarray) -> np.ndarray:
    """The level that many seconds after the key was let go, 1 before it."""
    x = np.clip(np.asarray(seconds) / RAPID_FADE_S, 0.0, 1.0)
    return (np.exp(-FADE_CURVE * x) - np.exp(-FADE_CURVE)) / (1.0 - np.exp(-FADE_CURVE))


def jump_beside_the_fade(signal: np.ndarray, sr: int, fine: int = 1) -> float:
    """The largest step from one sample to the next, as a share of the highest sample, with the step a set fade
    makes by itself taken out where the keys are let go. `fine`: over every stretch a sample long, wherever it begins.

    The fade is steepest as it sets off: 10 % of the level in its first sample. Let go at a crest of the sine that
    is a step of 10.5 % of the peak, at a zero crossing of 3.4 %, and where in its wave a key is let go is chance.
    So the sine that was held is drawn on through the fade, and what counts there is the step of what lies beside it.

    A drop in the very sample the key is let go can pass for the fade having set off a sample sooner: one by 15 % of
    the level reads 8.5 %, by 20 % 14.4 %. There the 12 % of a 9 begin at about 18 %; a fifth of a millisecond later,
    or where a note is struck, nothing is taken for the fade.
    """
    from scipy.signal import resample_poly
    signal = np.asarray(signal, dtype=np.float64)
    dense = resample_poly(signal, fine, 1) if fine > 1 else signal
    top = float(np.abs(dense).max()) if len(dense) else 0.0
    if top <= 0.0:
        return 0.0
    rate = sr * fine
    steps = np.abs(dense[fine:] - dense[:-fine]) / top
    period = int(sr / RAPID_HZ)
    level = np.sqrt(2.0 * np.convolve(signal ** 2, np.ones(period) / period, "same"))
    sounds = level > 0.1 * level.max()
    for end in np.flatnonzero(sounds[:-1] & ~sounds[1:]):
        def drawn(at: int):
            """The held sine through a fade from `at` on: how far off it is, where it lies, and itself."""
            lie = np.arange(at - int(0.008 * rate), at + int(0.0015 * rate))
            if lie[0] < 0 or lie[-1] >= len(dense):
                return None
            since = (lie - at) / rate
            turn = 2.0 * np.pi * RAPID_HZ * since
            waves = np.stack([np.sin(turn), np.cos(turn)], axis=1) * fade_out(since)[:, None]
            weights = np.linalg.lstsq(waves[::fine], dense[lie][::fine], rcond=None)[0]
            line = waves @ weights
            return float(np.sum((dense[lie] - line)[::fine] ** 2)), at, lie, line

        # The level is read over a period: the key was let go up to 3.5 ms before it is down, or just after.
        found = [f for k in range(int((end - 0.0035 * sr) * fine), int((end + 0.0015 * sr) * fine), fine) if (f := drawn(k))]
        if found and fine > 1:
            near = min(found, key=lambda f: f[0])[1]
            found = [f for k in range(near - fine, near + fine + 1) if (f := drawn(k))]
        if not found:
            continue
        _, at, lie, line = min(found, key=lambda f: f[0])
        beside = (dense[lie] - line) / top
        beside = np.abs(beside[fine:] - beside[:-fine])
        here = slice(at - int(0.0004 * rate), at + int(0.0012 * rate))
        mine = slice(here.start - lie[0], here.stop - lie[0])
        steps[here] = np.minimum(steps[here], SINE_ALONE + beside[mine])
    return float(steps.max())


def judge_rapid(takes, copy: bool = False) -> dict:
    """4-RapidRetrig: ten short notes begin and end without a jump."""
    sig, sr = takes[0]
    jump = jump_beside_the_fade(sig, sr, fine=8 if copy else 1)
    sounded = float(np.abs(sig).max()) > 1e-3
    # A sine of 262 Hz moves by 3.4 % of its peak from one sample to the
    # next. A note cut off or begun in mid-wave jumps by up to all of it.
    ten, nine, eight = (SINE_ALONE + (limit - SINE_ALONE) * COPY_OF_A_JUMP if copy else limit for limit in (0.08, 0.12, 0.2))
    score = 0 if not sounded else 10 if jump <= ten else 9 if jump <= nine else 8 if jump <= eight else 4
    return {"name": "4-RapidRetrig", "objective_score": score, "passed": score >= TARGET,
            "detail": f"ten notes of 30 ms with 1 ms attack and release: largest step between two samples "
                      f"beside the set fade {100 * jump:.1f} % of the peak (a sine of this pitch alone: 3.4 %; 9 up to {100 * nine:.1f} %)"}


SMOOTH = ("3-Smoothness", "LFO at 6 Hz on the cutoff under a 1047 Hz sine")
RECORDINGS = {
    "1-ADSR": ["env_adsr"],
    "2-Retrigger": ["env_retrig_1", "env_retrig_2"],
    "3-Smoothness": ["mod_zipper"],
    "4-RapidRetrig": ["env_rapid_retrig"],
    STEP_NAME: [STEP_RECORDING],
    RANDOM_NAME: [RANDOM_RECORDING],
}


def score_ur22_semantic(results: list[dict], calibration: dict) -> None:
    """Every test on the loopback by the rule of the capture; the lower score stands."""
    judge_copies(results, calibration, {name: (RECORDINGS[name], rule) for name, rule in {
        "1-ADSR": judge_adsr,
        "2-Retrigger": judge_retrigger,
        "3-Smoothness": lambda takes: judge_smooth(takes, *SMOOTH, copy=True),
        "4-RapidRetrig": lambda takes: judge_rapid(takes, copy=True),
        STEP_NAME: lambda takes: judge_steps(*takes[0]),
        RANDOM_NAME: lambda takes: judge_random(*takes[0]),
    }.items()})


def report(results: list[dict], judged: dict) -> None:
    print(f"    {judged['detail']} {'PASS' if judged['passed'] else 'FAIL'}")
    results.append(judged)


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
    print("\n  [1/6] Envelope against its controls...")
    setup_basic(SINE)
    sp(28, 1.0)  # filter_bypass: the level alone
    sp(fixture.get("env_attack", 40), ADSR["attack"])
    sp(fixture.get("env_decay", 41), ADSR["decay"])
    sp(fixture.get("env_sustain", 42), ADSR["sustain"])
    sp(fixture.get("env_release", 43), ADSR["release"])
    time.sleep(0.05)

    def strike(started):
        time.sleep(max(0.0, started + 0.3 - time.time()))
        adapter.note_on(84, 100)
        time.sleep(ADSR_HELD_S)
        adapter.note_off(84)

    sig, sr = record_while("env_adsr", 1.9, strike)
    report(results, judge_adsr([(sig, sr)]))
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

    takes = []
    for name in ("env_retrig_1", "env_retrig_2"):
        sig, sr = record_while(name, 0.9, struck)
        takes.append((sig, sr))
        time.sleep(0.2)
    report(results, judge_retrigger(takes))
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
    adapter.note_on(HELD_NOTE, 100)  # 1047 Hz: the cutoff swings across it
    time.sleep(0.5)
    sig, sr = record_and_load(ws_send, "mod_zipper", 2.5)
    adapter.note_off(84)
    sp(52, 0.0)
    report(results, judge_smooth([(sig, sr)], *SMOOTH))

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
    report(results, judge_rapid([(sig, sr)]))

    # ── 5: A step LFO on the cutoff sounds in its steps (#527) ──
    print(f"\n  [5/6] Step LFO on the cutoff, {len(STEP_LEVELS)} steps...")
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
    report(results, judge_steps(sig, sr, skip_s=0.0))

    # ── 6: The smooth random wave goes from value to value ──────
    print(f"\n  [6/6] Smooth random LFO on the cutoff, {RANDOM_RATE_HZ} values a second...")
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
    report(results, judge_random(sig, sr))

    total = sum(r["objective_score"] for r in results)
    max_s = len(results) * 10
    print(f"\n  LFO/Env Suite: {total:.1f}/{max_s} ({total/max(1,max_s)*100:.0f}%)")
    return results
