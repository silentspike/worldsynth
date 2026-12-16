"""Master EQ test suite — every band does what is set, and nothing that moves leaves a step.

  Band-1 … Band-8   a sine in the band: +12 dB and -12 dB set are +12 dB and -12 dB
  Neighbour         the band beside the tone lifts it by what the bell says
  Skirt             a tone at 16.7 kHz on the upper side of the 12 kHz band
  Moved-Band        a band put at 2 kHz with a Q of 4 (#483): a tone there
  Low-Shelf         the first band as a low shelf at 200 Hz, ±9 dB: a tone at 98 Hz
  High-Shelf        the last band as a high shelf at 5 kHz, ±9 dB: a tone at 12.5 kHz
  Gain-Ride         a gain turned from +12 dB to -12 dB and back under a held note
  Gain-Jump         the same gain set in jumps
  Freq-Ride         the band's frequency dragged 1 kHz → 250 Hz → 1 kHz under it
  Q-Ride            its Q turned 0.4 → 8 → 0.4

The EQ is eight bands in series (src/dsp/effects/eq.zig); each has a gain,
a frequency and a Q, and the first and the last can be shelves. Below
80 kHz they run at twice the sample rate. A bell with the linear gain G is
meant to be

    H(s) = (s² + (A/Q) s + 1) / (s² + s/(A Q) + 1),   A = sqrt(G)

and is a second-order filter matched to it: gain 1 at DC, the value, slope
and curvature of the bell at its peak, and its gain at one point fb above
it (18.5 kHz, or between the peak and 0.49 of the band's rate for a peak
close to it). A shelf is the analog RBJ shelf with qs = Q · 0.71/√2, its
poles and zeros matched to z = e^(sT) and its gain set at DC.
`band_filter` works out the same filter as the engine, from the same
formulas written a second time. What a band should do to a tone therefore
follows from the frequency of the tone, the sample rate and the setting
alone (`bell_db`, `shelf_db`); no number in this suite comes from a run.
Until 2026-11-20 a band set to +12 dB did +15.6 dB and one set to -6 dB did
-15.9 dB, and no suite measured it.

The bell mapped to the sample rate by the bilinear transform has the same
gain in the middle of a band and is 3.5 dB short at 16.7 kHz on the upper
side of the 12 kHz band; that is what the skirt test is for. Its tone is
the highest C an octave up.

The tones are the notes nearest to the middle of each band. Each is
recorded with the EQ flat and with its band up and down; the measure is the
level of the tone against the flat recording, so what the path does to the
tone at that frequency cancels. The master volume is low: with a band at
+12 dB the tone has to stay under the knee of the output stage.

For a gain, frequency or Q that moves, the measure is the energy between
the harmonics of the held note against all of it (`between_harmonics_db`),
next to the same note with the band at rest.

Every quantity is measured twice: on the capture of the engine and on what
came back through the UR22 loopback (`score_ur22_semantic`).
"""
import threading
import time

import numpy as np

from ..core.capture import record_raw, load_capture
from ..core import reference_take
from ..core.transport import TransportAdapter
from ..core.reading import TARGET
from .chorus_flanger_phaser import _note_hz, _steady
from .fx_distortion import tone_level_db, TOP_HZ
from .fx_mix import between_harmonics_db

_RECORDING_MAP: dict[str, list[str]] = {}

SINE = 0
MASTER_VOLUME = 5
EQ_GAIN_BASE = 88
# Frequency, Q and the shelves of the bands (#483, param.zig).
EQ_FREQ_BASE = 662
EQ_Q_BASE = 670
EQ_LOW_SHELF = 678
EQ_HIGH_SHELF = 679
# The design (#483): 0 Classic, the graphic EQ of before (the default; only
# the gains act), 1 Analog, the parametric bands these tests measure.
EQ_DESIGN = 680
ANALOG = 1.0
# Centres and Q of the eight bands (BAND_FREQS and BAND_Q in src/dsp/effects/eq.zig).
EQ_BANDS_HZ = (60, 170, 310, 600, 1000, 3000, 6000, 12000)
EQ_Q = 1.0 / 0.71
# Where a band is matched to the analog bell (MATCH_HZ, MATCH_SHARE, MATCH_ROOM,
# MOVING_SHARE there), the highest peak (TOP_SHARE), the rate the bands run
# at (OVERSAMPLE_BELOW_HZ) and the shelves' Q (SHELF_Q_PER_Q).
MATCH_HZ = 18500.0
MATCH_SHARE = 0.42
MATCH_ROOM = 1.25
MOVING_SHARE = 0.49
TOP_SHARE = 0.45
OVERSAMPLE_BELOW_HZ = 80000.0
SHELF_Q_PER_Q = 0.71 * np.sqrt(0.5)
GAIN_DB = 12.0
# A voice struck at 100 peaks at 0.14 per unit of volume; with a band at
# +12 dB that is 0.056 here, far under the knee of the output stage (0.90).
VOLUME = 0.1
# The note held under a moving band is 20 dB louder. A ride down to -12 dB
# takes the tone 24 dB under its level at rest, and the noise of a loopback
# stays: at 0.1 a ride without a fault read -55 dB there. At 1.0 the note
# peaks at 0.57 (-5 dBFS), still under the knee, and the same noise lies 20 dB lower.
HELD_VOLUME = 1.0
KNEE = 0.90
# The note nearest to the middle of each band.
BAND_NOTES = tuple(int(min(127, round(69 + 12 * np.log2(hz / 440.0)))) for hz in EQ_BANDS_HZ)
HELD_BAND = 4
NEIGHBOUR_BAND = 3  # the band below the held one
SKIRT_BAND = 7
SKIRT_NOTE = 120    # C10, 8372 Hz, played an octave up
SKIRT_OCTAVES = 1.0

RECORDINGS: dict[str, list[str]] = {}
for _band in range(len(EQ_BANDS_HZ)):
    RECORDINGS[f"Band-{_band + 1}"] = [f"eq_b{_band + 1}_flat", f"eq_b{_band + 1}_up", f"eq_b{_band + 1}_down"]
RECORDINGS["Neighbour"] = [f"eq_b{HELD_BAND + 1}_flat", "eq_neighbour"]
RECORDINGS["Skirt"] = ["eq_skirt_flat", "eq_skirt_up", "eq_skirt_down"]
# A band moved (#483): its frequency, its Q and its gain, and the tone nearest to it.
MOVED_BAND = 3
MOVED_HZ = 2000.0
MOVED_Q = 4.0
MOVED_DB = 9.0
MOVED_NOTE = 95     # B6, 1976 Hz
SHELF_DB = 9.0
LOW_SHELF_HZ = 200.0
LOW_SHELF_NOTE = 43     # G2, 98 Hz
HIGH_SHELF_HZ = 5000.0
HIGH_SHELF_NOTE = 127   # G9, 12544 Hz: well above the corner, where a bell there has long fallen back
RECORDINGS["Moved-Band"] = ["eq_moved_flat", "eq_moved"]
RECORDINGS["Low-Shelf"] = ["eq_low_flat", "eq_low_up", "eq_low_down"]
RECORDINGS["High-Shelf"] = ["eq_high_flat", "eq_high_up", "eq_high_down"]
RECORDINGS["Gain-Ride"] = ["eq_held_steady", "eq_held_ride"]
RECORDINGS["Gain-Jump"] = ["eq_held_steady", "eq_held_jump"]
RECORDINGS["Freq-Ride"] = ["eq_held_steady", "eq_held_freq"]
RECORDINGS["Q-Ride"] = ["eq_held_steady", "eq_held_q"]


def get_result_recording_map() -> dict[str, list[str]]:
    return dict(_RECORDING_MAP)


def analog_bell_db(hz: float, band_hz: float, gain_db: float, q: float = EQ_Q) -> float:
    """The analog bell a band is meant to be: its gain at `hz`, in dB."""
    gain = 10.0 ** (gain_db / 20.0)
    u = (hz / band_hz) ** 2
    return float(10.0 * np.log10(((1.0 - u) ** 2 + gain / q ** 2 * u) / ((1.0 - u) ** 2 + u / (gain * q ** 2))))


def band_rate(sr: int) -> float:
    """The rate the bands run at: twice the sample rate below 80 kHz."""
    return 2.0 * sr if sr < OVERSAMPLE_BELOW_HZ else float(sr)


def analog_shelf_db(hz: float, corner_hz: float, gain_db: float, high: bool, q: float = EQ_Q) -> float:
    """The analog shelf a band is meant to be: G below (low) or above (high) the corner, sqrt(G) at it."""
    a = np.sqrt(10.0 ** (gain_db / 20.0))
    qs = q * SHELF_Q_PER_Q
    u = (hz / corner_hz) ** 2
    mid = a / qs ** 2 * u
    wide = (a - u) ** 2 + mid
    narrow = (1.0 - a * u) ** 2 + mid
    return float(10.0 * np.log10(a * a * (narrow / wide if high else wide / narrow)))


def transformed_filter(band_hz: float, gain_db: float, rate: float, q: float = EQ_Q) -> tuple:
    """The bell through the bilinear transform at `rate`: (g, k, m0, m1, m2) of the state variable filter."""
    gain = 10.0 ** (gain_db / 20.0)
    k = 1.0 / (q * np.sqrt(gain))
    return float(np.tan(np.pi * band_hz / rate)), float(k), 1.0, float(k * (gain - 1.0)), 0.0


def matched_bell(band_hz: float, gain_db: float, rate: float, q: float = EQ_Q):
    """The matched bell at `rate` as (g, k, m0, m1, m2), or None where it is not realizable."""
    f0 = min(band_hz, TOP_SHARE * rate)
    base = min(MATCH_HZ, MATCH_SHARE * rate)
    match_hz = base if base >= MATCH_ROOM * f0 else np.sqrt(f0 * MOVING_SHARE * rate)
    gain = 10.0 ** (gain_db / 20.0)
    w0 = 2.0 * np.pi * f0 / rate
    x0 = np.sin(0.5 * w0) ** 2
    xb = np.sin(np.pi * match_hz / rate) ** 2
    ub = (match_hz / f0) ** 2
    peak_warp = (0.5 * w0 / np.tan(0.5 * w0)) ** 2
    point_warp = ((1.0 - xb / x0) / (1.0 - ub)) ** 2

    def half(damp: float):
        """One of the two polynomials: its value at half the rate, its first and its last coefficient."""
        at_peak = peak_warp * damp
        at_point = point_warp * ((1.0 - ub) ** 2 + damp * ub)
        c2 = ((at_point - 1.0) / xb - (at_peak - 1.0) / x0) / (xb - x0)
        c1 = (at_peak - 1.0) / x0 - c2 * x0
        if 1.0 + c1 + c2 <= 0.0:
            return None
        high = np.sqrt(1.0 + c1 + c2)
        root = (1.0 + high) ** 2 - c2
        if root < 0.0:
            return None
        first = 0.25 * ((1.0 + high) + np.sqrt(root))
        last = c2 / (16.0 * first)
        if not (high > 0.0 and abs(last) < abs(first) and first > last):
            return None
        return high, first, last

    zeros, poles = half(gain / q ** 2), half(1.0 / (gain * q ** 2))
    if zeros is None or poles is None:
        return None
    g = 1.0 / np.sqrt(poles[0])
    k = 2.0 * g * (poles[1] - poles[2])
    high = zeros[0] / poles[0]
    return float(g), float(k), float(high), float(2.0 * g * (zeros[1] - zeros[2]) - k * high), float(1.0 - high)


def _matched_pair(b: float, c: float, w: float) -> tuple:
    """s² + b s + c (s in units of w radians a sample) matched to 1 + p1 z⁻¹ + p2 z⁻²."""
    disc = b * b - 4.0 * c
    if disc < 0.0:
        radius = np.exp(-0.5 * b * w)
        return 1.0, -2.0 * radius * np.cos(0.5 * np.sqrt(-disc) * w), radius * radius
    root = np.sqrt(disc)
    e1, e2 = np.exp(0.5 * (-b + root) * w), np.exp(0.5 * (-b - root) * w)
    return 1.0, -(e1 + e2), e1 * e2


def svf_of(b: tuple, a: tuple) -> tuple:
    """The state variable filter (g, k, m0, m1, m2) of the stable biquad b(z)/a(z)."""
    below = a[0] - a[1] + a[2]
    g = np.sqrt((a[0] + a[1] + a[2]) / below)
    k = 2.0 * (a[0] - a[2]) / below / g
    m0 = (b[0] - b[1] + b[2]) / below
    m1 = (2.0 * (b[0] - b[2]) / below - m0 * k * g) / g
    m2 = ((b[0] + b[1] + b[2]) / below - m0 * g * g) / (g * g)
    return float(g), float(k), float(m0), float(m1), float(m2)


def shelf_filter(corner_hz: float, gain_db: float, rate: float, high: bool, q: float = EQ_Q) -> tuple:
    """The matched-z shelf at `rate` as (g, k, m0, m1, m2)."""
    f0 = min(corner_hz, TOP_SHARE * rate)
    gain = 10.0 ** (gain_db / 20.0)
    a = np.sqrt(gain)
    qs = q * SHELF_Q_PER_Q
    w = 2.0 * np.pi * f0 / rate
    wide = _matched_pair(np.sqrt(a) / qs, a, w)
    narrow = _matched_pair(np.sqrt(a) / (qs * a), 1.0 / a, w)
    zeros, poles = (narrow, wide) if high else (wide, narrow)
    scale = (1.0 if high else gain) * sum(poles) / sum(zeros)
    return svf_of(tuple(scale * z for z in zeros), poles)


def band_filter(band_hz: float, gain_db: float, sr: int, q: float = EQ_Q, shape: str = "bell") -> tuple:
    """The filter of a band as the engine works it out, at the rate it runs at: (g, k, m0, m1, m2).

    A state variable filter with the parameters g and k that puts out
    m0 input + m1 bandpass + m2 lowpass. `shape` is "bell", "low" or "high".
    """
    rate = band_rate(sr)
    if shape != "bell":
        return shelf_filter(band_hz, gain_db, rate, shape == "high", q)
    matched = matched_bell(band_hz, gain_db, rate, q)
    return matched if matched is not None else transformed_filter(min(band_hz, TOP_SHARE * rate), gain_db, rate, q)


def filter_db(hz: float, rate: float, g: float, k: float, m0: float, m1: float, m2: float) -> float:
    """The gain in dB at `hz` of a state variable filter at `rate` that puts out m0 input + m1 bandpass + m2 lowpass."""
    s = 1j * np.tan(np.pi * hz / rate) / g
    return float(20.0 * np.log10(abs(m0 + (m1 * s + m2) / (s * s + k * s + 1.0))))


def bell_db(hz: float, band_hz: float, gain_db: float, sr: int, q: float = EQ_Q) -> float:
    """What a band at `band_hz` set to `gain_db` does to a tone at `hz`, in dB."""
    return filter_db(hz, band_rate(sr), *band_filter(band_hz, gain_db, sr, q))


def shelf_db(hz: float, corner_hz: float, gain_db: float, sr: int, high: bool, q: float = EQ_Q) -> float:
    """What a shelf with its corner at `corner_hz` set to `gain_db` does to a tone at `hz`, in dB."""
    return filter_db(hz, band_rate(sr), *band_filter(corner_hz, gain_db, sr, q, "high" if high else "low"))


def _level_score(error_db: float, close_db: float) -> int:
    error = abs(error_db)
    return 10 if error <= close_db else 9 if error <= 2 * close_db else 8 if error <= 4 * close_db else 6 if error <= 1.5 else 3


def _judge(load, close_db: float = 0.1) -> list[dict]:
    """Measure and score all tests on one path.

    `load(name)` returns (left, right, sample_rate) or None. `close_db` is how
    near to the bell a level has to be for the full score.
    """
    judged: list[dict] = []

    def mono(name: str):
        recording = load(name)
        if recording is None:
            return None
        left, right, sr = recording
        return _steady(left, sr) + _steady(right, sr), sr

    def lift_db(name: str, flat: str, hz: float):
        changed, reference = mono(name), mono(flat)
        if changed is None or reference is None:
            return None
        return tone_level_db(changed[0], changed[1], hz) - tone_level_db(reference[0], reference[1], hz), changed[1]

    for band, note in enumerate(BAND_NOTES):
        key = f"eq_b{band + 1}"
        hz = _note_hz(note)
        up, down = lift_db(f"{key}_up", f"{key}_flat", hz), lift_db(f"{key}_down", f"{key}_flat", hz)
        if up is None or down is None:
            continue
        sr = up[1]
        should_up = bell_db(hz, EQ_BANDS_HZ[band], GAIN_DB, sr)
        should_down = bell_db(hz, EQ_BANDS_HZ[band], -GAIN_DB, sr)
        worst = max(abs(up[0] - should_up), abs(down[0] - should_down))
        score = _level_score(worst, close_db)
        judged.append({
            "name": f"Band-{band + 1}", "objective_score": score, "passed": score >= TARGET, "gate": "quality",
            "detail": f"{EQ_BANDS_HZ[band]}Hz band, tone at {hz:.0f}Hz: {up[0]:+.2f}dB (should be {should_up:+.2f}), "
                      f"{down[0]:+.2f}dB (should be {should_down:+.2f})",
            "up_db": up[0], "down_db": down[0], "error_db": worst,
        })

    hz = _note_hz(BAND_NOTES[HELD_BAND])
    beside = lift_db("eq_neighbour", f"eq_b{HELD_BAND + 1}_flat", hz)
    if beside is not None:
        should = bell_db(hz, EQ_BANDS_HZ[NEIGHBOUR_BAND], GAIN_DB, beside[1])
        score = _level_score(beside[0] - should, close_db)
        judged.append({
            "name": "Neighbour", "objective_score": score, "passed": score >= TARGET, "gate": "quality",
            "detail": f"{EQ_BANDS_HZ[NEIGHBOUR_BAND]}Hz band at +{GAIN_DB:.0f}dB lifts a tone at {hz:.0f}Hz by "
                      f"{beside[0]:+.2f}dB (should be {should:+.2f})",
            "lift_db": beside[0], "error_db": beside[0] - should,
        })

    skirt_hz = _note_hz(SKIRT_NOTE) * 2.0 ** SKIRT_OCTAVES
    up, down = lift_db("eq_skirt_up", "eq_skirt_flat", skirt_hz), lift_db("eq_skirt_down", "eq_skirt_flat", skirt_hz)
    if up is not None and down is not None:
        band_hz = EQ_BANDS_HZ[SKIRT_BAND]
        should_up = bell_db(skirt_hz, band_hz, GAIN_DB, up[1])
        should_down = bell_db(skirt_hz, band_hz, -GAIN_DB, up[1])
        worst = max(abs(up[0] - should_up), abs(down[0] - should_down))
        score = _level_score(worst, close_db)
        judged.append({
            "name": "Skirt", "objective_score": score, "passed": score >= TARGET, "gate": "quality",
            "detail": f"{band_hz}Hz band, tone at {skirt_hz:.0f}Hz: {up[0]:+.2f}dB (should be {should_up:+.2f}), "
                      f"{down[0]:+.2f}dB (should be {should_down:+.2f}); the analog bell "
                      f"{analog_bell_db(skirt_hz, band_hz, GAIN_DB):+.2f}dB",
            "up_db": up[0], "down_db": down[0], "error_db": worst,
        })

    moved_hz = _note_hz(MOVED_NOTE)
    moved = lift_db("eq_moved", "eq_moved_flat", moved_hz)
    if moved is not None:
        should = bell_db(moved_hz, MOVED_HZ, MOVED_DB, moved[1], MOVED_Q)
        score = _level_score(moved[0] - should, close_db)
        judged.append({
            "name": "Moved-Band", "objective_score": score, "passed": score >= TARGET, "gate": "quality",
            "detail": f"band {MOVED_BAND + 1} at {MOVED_HZ:.0f}Hz, Q {MOVED_Q:g}, {MOVED_DB:+.0f}dB: a tone at "
                      f"{moved_hz:.0f}Hz {moved[0]:+.2f}dB (should be {should:+.2f})",
            "lift_db": moved[0], "error_db": moved[0] - should,
        })

    for name, key, corner_hz, note, high in (("Low-Shelf", "eq_low", LOW_SHELF_HZ, LOW_SHELF_NOTE, False),
                                             ("High-Shelf", "eq_high", HIGH_SHELF_HZ, HIGH_SHELF_NOTE, True)):
        tone_hz = _note_hz(note)
        up, down = lift_db(f"{key}_up", f"{key}_flat", tone_hz), lift_db(f"{key}_down", f"{key}_flat", tone_hz)
        if up is None or down is None:
            continue
        should_up = shelf_db(tone_hz, corner_hz, SHELF_DB, up[1], high)
        should_down = shelf_db(tone_hz, corner_hz, -SHELF_DB, up[1], high)
        worst = max(abs(up[0] - should_up), abs(down[0] - should_down))
        score = _level_score(worst, close_db)
        judged.append({
            "name": name, "objective_score": score, "passed": score >= TARGET, "gate": "quality",
            "detail": f"shelf at {corner_hz:.0f}Hz, tone at {tone_hz:.0f}Hz: {up[0]:+.2f}dB (should be {should_up:+.2f}), "
                      f"{down[0]:+.2f}dB (should be {should_down:+.2f}); the analog shelf "
                      f"{analog_shelf_db(tone_hz, corner_hz, SHELF_DB, high):+.2f}dB",
            "up_db": up[0], "down_db": down[0], "error_db": worst,
        })

    steady = mono("eq_held_steady")
    for name, recording in (("Gain-Ride", "eq_held_ride"), ("Gain-Jump", "eq_held_jump"),
                            ("Freq-Ride", "eq_held_freq"), ("Q-Ride", "eq_held_q")):
        moved = mono(recording)
        if steady is None or moved is None:
            continue
        steady_db = between_harmonics_db(steady[0], steady[1], hz, top_hz=TOP_HZ)
        blind = reference_take.blind([steady], moved, hz, steady_db)
        if blind:
            judged.append(reference_take.not_judged(name, blind))
            continue
        moved_db = between_harmonics_db(moved[0], moved[1], hz, top_hz=TOP_HZ)
        # A gain that moves is a tone whose level moves: that puts energy
        # next to the tone by itself, the more the faster it moves. The
        # engine glides and leaves 86 dB and more; a gain that steps by 1 dB
        # leaves 53 to 68 (where in the period it falls makes the difference).
        score = reference_take.moved_score(moved_db, steady_db)
        judged.append({
            "name": name, "objective_score": score, "passed": score >= TARGET, "gate": "quality",
            "detail": f"between the harmonics {moved_db:.1f}dB (gain at rest {steady_db:.1f}dB)",
            "between_db": moved_db, "between_steady_db": steady_db,
        })
    return judged


def score_ur22_semantic(results: list[dict], calibration: dict) -> None:
    """Judge the loopback recordings by the same measurements as the captures.

    Levels are differences between two recordings of the same tone, so the
    gain and the response of the loopback cancel; what remains is its noise
    under the quietest recording, and a level there has to be within 0.2 dB
    of the bell for the full score. The lower of the two scores stands.
    """
    from ..core.capture import load_ur22_segment

    by_name = {result.get("name"): result for result in results}
    for judged in _judge(lambda name: load_ur22_segment(name, calibration=calibration), close_db=0.2):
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


def ride_gain(t: float) -> float:
    """The gain of the ride at `t` of its way (0 to 1): from +12 dB down to -12 dB and back."""
    return GAIN_DB * (2.0 * abs(2.0 * t - 1.0) - 1.0)


# The jumps of the jump test: (share of the recording, gain in dB).
JUMPS = ((0.0, GAIN_DB), (0.2, -GAIN_DB), (0.4, 6.0), (0.6, 0.0), (0.8, GAIN_DB))


def ride_freq(t: float) -> float:
    """The held band's frequency at `t` of its way: 1 kHz down to 250 Hz and back, in octaves."""
    return EQ_BANDS_HZ[HELD_BAND] * 0.25 ** (1.0 - abs(2.0 * t - 1.0))


def ride_q(t: float) -> float:
    """The held band's Q at `t` of its way: 0.4 up to 8 and back, in octaves."""
    return 0.4 * 20.0 ** (1.0 - abs(2.0 * t - 1.0))


def run_eq_suite(adapter: TransportAdapter, calibration: dict) -> list[dict]:
    """Run the tests of the master EQ."""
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

    def record(name: str, note: int, duration_s: float = 2.0, during=None):
        flush()
        adapter.note_on(note, 100)
        time.sleep(0.6)  # attack, and a gain that was set has arrived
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
            raise RuntimeError(f"{name} peaks at {highest:.2f}: over the knee of the output stage, not a test of the EQ")

    def set_band(band: int, gain_db: float):
        sp(EQ_GAIN_BASE + band, gain_db)

    def put_band(band: int, hz: float, q: float = EQ_Q):
        sp(EQ_FREQ_BASE + band, hz)
        sp(EQ_Q_BASE + band, q)

    def home():
        """Analog, every band flat, where it starts, a bell."""
        sp(EQ_DESIGN, ANALOG)
        for band in range(len(EQ_BANDS_HZ)):
            set_band(band, 0.0)
            put_band(band, EQ_BANDS_HZ[band])
        sp(EQ_LOW_SHELF, 0.0)
        sp(EQ_HIGH_SHELF, 0.0)

    adapter.reset()
    sp(fixture.get("osc_engine", 10), SINE)
    sp(fixture.get("osc_level", 13), 1.0)
    sp(28, 1.0)  # filter_bypass: the plain oscillator
    sp(MASTER_VOLUME, VOLUME)
    home()

    for band, note in enumerate(BAND_NOTES):
        key = f"eq_b{band + 1}"
        print(f"\n  [{band + 1}/16] {EQ_BANDS_HZ[band]} Hz band, tone at {_note_hz(note):.0f} Hz: flat, up, down...")
        record(f"{key}_flat", note)
        set_band(band, GAIN_DB)
        record(f"{key}_up", note)
        set_band(band, -GAIN_DB)
        record(f"{key}_down", note)
        set_band(band, 0.0)

    held = BAND_NOTES[HELD_BAND]
    print(f"\n  [9/16] The band beside a tone at {_note_hz(held):.0f} Hz...")
    set_band(NEIGHBOUR_BAND, GAIN_DB)
    record("eq_neighbour", held)
    set_band(NEIGHBOUR_BAND, 0.0)

    octave = fixture.get("osc_octave", 12)
    print(f"\n  [10/16] The upper side of the {EQ_BANDS_HZ[SKIRT_BAND]} Hz band, "
          f"tone at {_note_hz(SKIRT_NOTE) * 2.0 ** SKIRT_OCTAVES:.0f} Hz...")
    sp(octave, SKIRT_OCTAVES)
    record("eq_skirt_flat", SKIRT_NOTE)
    set_band(SKIRT_BAND, GAIN_DB)
    record("eq_skirt_up", SKIRT_NOTE)
    set_band(SKIRT_BAND, -GAIN_DB)
    record("eq_skirt_down", SKIRT_NOTE)
    set_band(SKIRT_BAND, 0.0)
    sp(octave, 0.0)

    print(f"\n  [11/16] Band {MOVED_BAND + 1} at {MOVED_HZ:.0f} Hz, Q {MOVED_Q:g}, tone at {_note_hz(MOVED_NOTE):.0f} Hz...")
    record("eq_moved_flat", MOVED_NOTE)
    put_band(MOVED_BAND, MOVED_HZ, MOVED_Q)
    set_band(MOVED_BAND, MOVED_DB)
    record("eq_moved", MOVED_NOTE)
    home()

    for step, (key, flag, band, corner_hz, note) in enumerate((
            ("eq_low", EQ_LOW_SHELF, 0, LOW_SHELF_HZ, LOW_SHELF_NOTE),
            ("eq_high", EQ_HIGH_SHELF, len(EQ_BANDS_HZ) - 1, HIGH_SHELF_HZ, HIGH_SHELF_NOTE))):
        print(f"\n  [{12 + step}/16] Band {band + 1} as a shelf at {corner_hz:.0f} Hz, tone at {_note_hz(note):.0f} Hz...")
        record(f"{key}_flat", note)
        sp(flag, 1.0)
        put_band(band, corner_hz)
        set_band(band, SHELF_DB)
        record(f"{key}_up", note)
        set_band(band, -SHELF_DB)
        record(f"{key}_down", note)
        home()

    print("\n  [14/16] A gain at rest, turned and set in jumps under a held note...")
    sp(MASTER_VOLUME, HELD_VOLUME)
    set_band(HELD_BAND, GAIN_DB)
    record("eq_held_steady", held, 4.0)

    def ride(started: float, duration_s: float, steps: int = 160):
        for step in range(steps + 1):
            t = step / steps
            set_band(HELD_BAND, ride_gain(t))
            wait = started + t * duration_s - time.time()
            if wait > 0:
                time.sleep(wait)

    record("eq_held_ride", held, 4.0, during=ride)

    def jump(started: float, duration_s: float):
        for share, gain_db in JUMPS:
            wait = started + share * duration_s - time.time()
            if wait > 0:
                time.sleep(wait)
            set_band(HELD_BAND, gain_db)

    record("eq_held_jump", held, 4.0, during=jump)

    def drag(param_id: int, value_at):
        def during(started: float, duration_s: float, steps: int = 160):
            for step in range(steps + 1):
                t = step / steps
                sp(param_id, value_at(t))
                wait = started + t * duration_s - time.time()
                if wait > 0:
                    time.sleep(wait)
        return during

    print("\n  [15/16] The band's frequency dragged under the held note...")
    set_band(HELD_BAND, GAIN_DB)
    record("eq_held_freq", held, 4.0, during=drag(EQ_FREQ_BASE + HELD_BAND, ride_freq))
    put_band(HELD_BAND, EQ_BANDS_HZ[HELD_BAND])
    print("\n  [16/16] The band's Q turned under the held note...")
    record("eq_held_q", held, 4.0, during=drag(EQ_Q_BASE + HELD_BAND, ride_q))

    home()
    sp(MASTER_VOLUME, 1.0)
    sp(28, 0.0)
    flush()

    results = _judge(captures.get)
    for result in results:
        print(f"    {result['name']:<10} {result['objective_score']:>4.1f}  {result['detail']}")
    total = sum(r["objective_score"] for r in results)
    print(f"\n  EQ Suite: {total:.1f}/{len(RECORDINGS) * 10}")
    return results
