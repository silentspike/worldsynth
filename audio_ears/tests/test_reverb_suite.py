"""The reverb suite passes a reverb that keeps its promises and fails one that breaks them, on recordings made here.

Each recording is what the engine is to give for a check (a tail that
decays as Decay says, a law of damping, sides apart, silence, a type built
by its tables), and then is spoiled in one way.
"""
import numpy as np
import pytest
from scipy.signal import istft, stft

from audio_ears.analyzers.objective.spectrum import audible_rms_db
from audio_ears.core.checks import INTERNAL, UR22, MissingTake, run_checks
from audio_ears.core.reading import judge
from audio_ears.suites import reverb

SR = 48000
# The gains of the early taps (reverb_fdn.zig, ER_GAINS).
ER_GAINS = (0.85, 0.75, 0.68, 0.60, 0.53, 0.47, 0.41, 0.36, 0.31, 0.27, 0.23, 0.20)


class FakeTakes:
    """Recordings by name, as a run reads them from one path."""

    def __init__(self, recordings, path=INTERNAL, calibration=None):
        self.recordings = recordings
        self.path = path
        self.calibration = calibration
        self.sr = SR
        self.health_issues = []

    def stereo(self, name):
        if name not in self.recordings:
            raise MissingTake(name)
        left, right = self.recordings[name]
        return np.asarray(left, dtype=np.float64), np.asarray(right, dtype=np.float64), SR

    def mono(self, name):
        left, right, sr = self.stereo(name)
        return (left + right) * 0.5, sr

    def limit(self, internal, ur22):
        return ur22 if self.path == UR22 else internal


class AtRest:
    """An adapter for checks that play nothing."""
    fixture = {}


def _result(check_name, takes):
    check = next(c for c in reverb.CHECKS if c.name == check_name)
    return judge(check.name, check.gate, check.judge(takes))


def _readings(result, *words):
    return [r for r in result["readings"] if all(word in r["what"] for word in words)]


def _n(seconds):
    return int(round(seconds * SR))


def _noise(seconds, seed, sigma=0.1):
    return sigma * np.random.default_rng(seed).standard_normal(_n(seconds))


def _pink(seconds, seed, sigma=0.1):
    """Noise of equal energy in every octave from 10 Hz, as the engine's pink noise."""
    n = _n(seconds)
    white = np.fft.rfft(np.random.default_rng(seed).standard_normal(n))
    freqs = np.fft.rfftfreq(n, 1.0 / SR)
    white[freqs < 10.0] = 0.0
    white[freqs >= 10.0] /= np.sqrt(freqs[freqs >= 10.0])
    pink = np.fft.irfft(white, n)
    return sigma * pink / np.std(pink)


def _decaying(t60_s, seconds, seed, sigma=0.1):
    return _noise(seconds, seed, sigma) * 10.0 ** (-3.0 * np.arange(_n(seconds)) / SR / t60_s)


def _following(law, seconds, seed):
    """Pink noise in which each frequency decays as `law` says, made frame by frame of a short-time spectrum."""
    n = _n(seconds)
    freqs, times, spectrum = stft(_pink(seconds, seed), fs=SR, nperseg=1024, noverlap=768)
    t60 = np.asarray(law(np.maximum(freqs, 1.0)), dtype=np.float64)
    _, tail = istft(spectrum * 10.0 ** (-3.0 * times[None, :] / t60[:, None]), fs=SR, nperseg=1024, noverlap=768)
    return tail[:n]


def _take(left, right, total_s):
    """A take: silence until the burst, then the early part of the answer (as loud as the tail begins,
    and as long as the reverb's early reflections last), then the two sides, cut to the length of the take.
    The decay of the late reverb begins where the early part ends, and the suite reads it from there."""
    n, lead, early = _n(total_s), int(reverb.BURST_AT_S * SR), int(reverb.early_s() * SR)
    sides = []
    for tail in (left, right):
        side = np.zeros(n)
        sound = np.concatenate([tail[:early], tail])
        m = min(len(sound), n - lead)
        side[lead:lead + m] = sound[:m]
        sides.append(side)
    return sides[0], sides[1]


def _held_envelope(t60_s):
    """Silence, noise held for HOLD_S, then its decay: the envelope of a take of the late tail."""
    n, lead, held = _n(reverb._held_take_s()), int(reverb.BURST_AT_S * SR), int(reverb.HOLD_S * SR)
    envelope = np.zeros(n)
    envelope[lead:lead + held] = 1.0
    envelope[lead + held:] = 10.0 ** (-3.0 * np.arange(n - lead - held) / SR / t60_s)
    return envelope


def test_the_reverb_names_its_recordings_shows_what_is_not_built_and_refuses_a_test_it_does_not_have():
    names = reverb.get_result_recording_map()
    assert set(names) == {check.name for check in reverb.CHECKS if check.not_built is None}
    assert names["1-DecayTime"] == ["rev_decay_10", "rev_decay_30"]
    assert names["11-TypeSpring"] == ["rev_type_spring_onset", "rev_type_spring_decay"]
    shown = run_checks(AtRest(), {}, reverb.CHECKS, test_filter={"13-TypeCharacter", "14-Convolution"})
    assert [r["name"] for r in shown] == ["13-TypeCharacter", "14-Convolution"]
    assert all(r["informational"] and r["detail"].startswith("NOT RUN") for r in shown)
    with pytest.raises(ValueError, match="no such test: 99-Nothing"):
        run_checks(None, {}, reverb.CHECKS, test_filter={"99-Nothing"})


def test_a_reverb_that_rings_as_decay_says_passes_and_one_that_rings_half_as_long_does_not():
    def recordings(share):
        out = {}
        for knob in reverb.DECAYS:
            total = reverb.decay_take_s(reverb.decay_s(knob))
            t60 = share * reverb.decay_s(knob)
            out[f"rev_decay_{round(knob * 100)}"] = _take(_decaying(t60, total, 1), _decaying(t60, total, 2), total)
        return out

    right = _result("1-DecayTime", FakeTakes(recordings(1.0)))
    # Two decays scatter by 4.7 % at 125 Hz on their own (ISO 3382-2); from 500 Hz up by 2.3 % at most.
    for reading in right["readings"]:
        if "125 Hz" not in reading["what"] and "250 Hz" not in reading["what"]:
            assert reading["score"] >= 9.0, reading
    half = _result("1-DecayTime", FakeTakes(recordings(0.5)))
    assert half["objective_score"] < 5.0
    assert "set_decay" in half["detail"]


def test_the_damping_is_held_to_its_law_above_and_to_decay_below():
    recordings = {}
    for knob, damping in reverb.DAMPED:
        by_law = reverb.law(0, 0.5, knob, damping, SR)
        total = reverb.decay_take_s(reverb.decay_s(knob))
        recordings[reverb._damped_name(knob, damping)] = _take(_following(by_law, total, 3), _following(by_law, total, 4), total)
    result = _result("2-Damping", FakeTakes(recordings))
    above = [r for r in result["readings"] if any(band in r["what"] for band in ("1 kHz", "2 kHz", "4 kHz", "8 kHz"))]
    assert len(above) == 4 * 4 * 2
    for reading in above:
        assert reading["score"] >= 9.0, reading
    # By the engine's law the lows ring as Decay says at any damping.
    kept = _readings(result, "decay 0.3, damping 0.9", "T30 at 500 Hz")
    assert len(kept) == 1
    assert kept[0]["measured"] > 0.93 * reverb.decay_s(0.3) and kept[0]["score"] >= 9.0, kept


def test_a_shelf_of_first_order_that_takes_a_fifth_from_the_lows_is_shown():
    # The engine's shelf until 2026-11-26: (G s + w) / (s + w) with its pole
    # at 2 kHz in every line. Deep, it cut 500 Hz short at a long decay.
    knob, damping = 0.3, 0.9
    lines = np.asarray(reverb.lengths(0, 0.5), dtype=np.float64)
    total = reverb.decay_s(knob) * SR

    def first_order(f):
        top = 10.0 ** (-3.0 * lines * (1.0 / reverb.hf_ratio(damping) - 1.0) / total)
        k = np.tan(np.pi * reverb.DAMP_SHELF_HZ / SR)
        w2 = np.tan(np.pi * np.clip(np.atleast_1d(f), 0.0, 0.5 * SR) / SR)[:, None] ** 2
        shelf_db = -10.0 * np.log10((top[None, :] ** 2 * w2 + k * k) / (w2 + k * k))
        return 60.0 / ((60.0 * lines / total + shelf_db).sum(axis=1) / lines.sum() * SR)

    recordings = {}
    for k, d in reverb.DAMPED:
        law = first_order if (k, d) == (knob, damping) else reverb.law(0, 0.5, k, d, SR)
        seconds = reverb.decay_take_s(reverb.decay_s(k))
        recordings[reverb._damped_name(k, d)] = _take(_following(law, seconds, 3), _following(law, seconds, 4), seconds)
    result = _result("2-Damping", FakeTakes(recordings))
    leak = _readings(result, "decay 0.3, damping 0.9", "T30 at 500 Hz")
    assert len(leak) == 1
    assert leak[0]["measured"] < 0.9 * reverb.decay_s(knob) and leak[0]["score"] < 9.0, leak


def _click(seed=7):
    """The click of 3-Colour: white noise under a millisecond up and a millisecond down."""
    n = 100
    at = np.arange(n)
    shape = np.minimum(at / 48.0, 1.0) * np.exp(-5.0 * np.maximum(at - 48, 0) / 48.0)
    return 0.3 * np.random.default_rng(seed).standard_normal(n) * shape


def _answer(seed, t60_s=3.14):
    """What a colourless reverb answers a single sample with: nothing until its first reflection, then a decay."""
    n = _n(reverb._colour_take_s() - reverb.BURST_AT_S)
    answer = _decaying(t60_s, n / SR, seed)
    answer[:reverb.ER_TAPS[0][0]] = 0.0
    return answer


def _click_take(answer_left, answer_right, dry_right=0.0):
    """The take of 3-Colour: a click on the left at a mix of a half, and what the reverb made of it on both sides."""
    n, lead = _n(reverb._colour_take_s()), int(reverb.BURST_AT_S * SR)
    click = _click()
    left, right = np.zeros(n), np.zeros(n)
    left[lead:lead + len(click)] += reverb.CLICK_MIX * click
    right[lead:lead + len(click)] += dry_right * click
    for side, answer in ((left, answer_left), (right, answer_right)):
        wet = reverb.CLICK_MIX * np.convolve(click, answer)[:n - lead]
        side[lead:lead + len(wet)] += wet
    return left, right


def test_a_colourless_answer_passes_and_one_with_a_mode_that_rings_does_not():
    left, right = _answer(5), _answer(6)
    clean = _result("3-Colour", FakeTakes({"rev_colour": _click_take(left, right)}))
    assert clean["objective_score"] >= 9.0, clean["detail"]
    t = np.arange(len(left)) / SR
    mode = 0.025 * np.sin(2.0 * np.pi * 2000.0 * t) * 10.0 ** (-3.0 * t / 3.14)
    mode[:reverb.ER_TAPS[0][0]] = 0.0
    ringing = _result("3-Colour", FakeTakes({"rev_colour": _click_take(left + mode, right)}))
    assert ringing["objective_score"] < 9.0
    assert "2004 Hz" in ringing["detail"] or "1992 Hz" in ringing["detail"]


def test_dry_sound_on_the_side_that_is_to_hold_the_reverb_alone_is_shown():
    spoiled = _result("3-Colour", FakeTakes({"rev_colour": _click_take(_answer(5), _answer(6), dry_right=0.05)}))
    control = _readings(spoiled, "the right side while the click sounds")
    assert len(control) == 1 and control[0]["score"] < 9.0, control
    assert spoiled["objective_score"] < 9.0


def test_sides_apart_pass_and_sides_that_cancel_do_not():
    envelope = _held_envelope(reverb.decay_s(0.3))
    n = len(envelope)
    left, right = _noise(n / SR, 7) * envelope, _noise(n / SR, 8) * envelope
    apart = _result("4-Stereo", FakeTakes({"rev_stereo": (left, right)}))
    assert apart["objective_score"] >= 9.0, apart["detail"]
    opposed = _result("4-Stereo", FakeTakes({"rev_stereo": (left, -left)}))
    assert opposed["objective_score"] < 3.0
    assert _readings(opposed, "at the same moment")[0]["measured"] == pytest.approx(-1.0)


def test_the_reverb_is_silent_once_its_tail_has_died_away_and_over_the_loop_adds_nothing_to_its_floor():
    total = reverb.BURST_AT_S + reverb.BURST_S + reverb.IDLE_AFTER_S + reverb.IDLE_S + 0.1
    tail = _decaying(reverb.decay_s(reverb.IDLE_KNOB), total - reverb.BURST_AT_S, 9)
    quiet = _take(tail, 0.9 * tail, total)
    assert _result("5-IdleFloor", FakeTakes({"rev_idle": quiet}))["objective_score"] == 10.0
    rng = np.random.default_rng(10)
    hiss = tuple(side + 1e-5 * rng.standard_normal(len(side)) for side in quiet)
    assert _result("5-IdleFloor", FakeTakes({"rev_idle": hiss}))["objective_score"] < 9.0
    # Over the loop: its own floor, as the calibration measured it on a silence of its own.
    floor = [1e-4 * rng.standard_normal(len(quiet[0])) for _ in range(4)]
    calibration = {"ur22_noise_floor_db": audible_rms_db((floor[2] + floor[3]) * 0.5, SR)}
    loop = (quiet[0] + floor[0], quiet[1] + floor[1])
    assert _result("5-IdleFloor", FakeTakes({"rev_idle": loop}, UR22, calibration))["objective_score"] >= 9.0
    doubled = (loop[0] + floor[2], loop[1] + floor[3])
    assert _result("5-IdleFloor", FakeTakes({"rev_idle": doubled}, UR22, calibration))["objective_score"] < 9.0
    check = next(c for c in reverb.CHECKS if c.name == "5-IdleFloor")
    with pytest.raises(MissingTake, match="ur22_noise_floor_db"):
        check.judge(FakeTakes({"rev_idle": loop}, UR22, {}))


def test_controls_that_glide_pass_and_one_that_jumps_does_not():
    t = np.arange(int(5.5 * SR)) / SR
    sine = 0.3 * np.sin(2.0 * np.pi * 659.255 * t)
    assert _result("6-Turned", FakeTakes({"rev_turned": (sine, sine)}))["objective_score"] == 10.0
    stepped = sine.copy()
    stepped[int(2.0 * SR):] += 0.01
    jumped = _result("6-Turned", FakeTakes({"rev_turned": (stepped, stepped)}))
    assert jumped["objective_score"] < 9.0
    assert _readings(jumped, "decay 0.7 to 0.9")[0]["score"] < 9.0


def _onset_take(kind, early=0, late_at=None, seed=11):
    """The structure as the engine is to make it: white noise hard left, half dry; the right holds only the reverb."""
    n = int((reverb.ONSET_TAKE_S + 0.3) * SR)
    start, length = int(reverb.BURST_AT_S * SR), int(reverb.BURST_S * SR)
    dry = np.zeros(n)
    dry[start:start + length] = _noise(reverb.BURST_S, seed, 0.2)[:length] * np.minimum(1.0, np.arange(length) / 48.0)
    into = 0.5 * dry  # (L + R) / 2 into the reverb
    er_level = 0.5 - 0.3 * reverb.ONSET_SIZE
    left, right = 0.5 * dry, np.zeros(n)  # mix 0.5
    for i, tap in enumerate(reverb.ER_TAPS[kind]):
        d = tap + early
        own, other = (left, right) if i % 2 == 0 else (right, left)
        own[d:] += 0.5 * er_level * ER_GAINS[i] * into[:-d]
        other[d:] += 0.5 * er_level * ER_GAINS[i] * 0.3 * into[:-d]
    if late_at is None:
        late_at = reverb.predelay(reverb.ONSET_SIZE) + reverb.lengths(kind, reverb.ONSET_SIZE)[0] + 10
    # Line 0 on the left: the input through the four all-passes at once, an eighth into each line, a fifth out.
    left[late_at:] += 0.5 * 0.2 * (0.7 ** 4 / 8.0) * into[:-late_at]
    return left, right


def test_a_type_built_as_its_tables_say_passes_and_one_built_otherwise_does_not():
    spring, plate = reverb.TYPES.index("spring"), reverb.TYPES.index("plate")

    def structure(take):
        return judge("type", "quality", reverb.type_structure(FakeTakes({"rev_type_spring_onset": take}), spring))

    built = structure(_onset_take(spring))
    assert built["objective_score"] >= 9.0, built["detail"]
    # The early taps read a sample short, as process_early_reflections reads them.
    short = _readings(structure(_onset_take(spring, early=-1)), "first early reflection")[0]
    assert short["measured"] == reverb.ER_TAPS[spring][0] - 1 and short["score"] < 9.0
    # The late reverb from the plate's line in the spring.
    other = reverb.predelay(reverb.ONSET_SIZE) + reverb.lengths(plate, reverb.ONSET_SIZE)[0]
    assert _readings(structure(_onset_take(spring, late_at=other)), "late reverb")[0]["score"] < 9.0
