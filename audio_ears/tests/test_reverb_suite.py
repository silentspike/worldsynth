"""The reverb suite passes a reverb that keeps its promises and fails one that breaks them, on recordings made here.

Each recording is what the engine is to give for a check (a tail that
decays as Decay says, a law of damping, sides apart, silence, a type built
by its tables), and then is spoiled in one way.
"""
import math
import time

import numpy as np
import pytest
from scipy.signal import istft, stft

from audio_ears.analyzers.objective.spectrum import audible_rms_db
from audio_ears.core.checks import INTERNAL, UR22, MissingTake, Rig, run_checks
from audio_ears.core.reading import judge, near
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


def _ringing(damping=0.9, late_s=0.0, lows=1.0):
    """The tail of a burst in the undamped room, and from the turn on (`late_s` after it was asked for) as the law of `damping` has it."""
    total = reverb.BURST_AT_S + reverb.RINGING_AFTER_S[1] + 0.1
    n, turn = _n(total), _n(reverb.RINGING_TURN_S + late_s)
    sides = []
    for seed in (21, 22):
        freqs, times, spectrum = stft(_pink(total, seed), fs=SR, nperseg=1024, noverlap=768)
        f = np.maximum(freqs, 1.0)
        rate = [60.0 / np.asarray(reverb.law(0, 0.5, reverb.RINGING_KNOB, d, SR)(f), dtype=np.float64) for d in (0.0, damping)]
        rate[1] = np.where(f < 1000.0, rate[1] * lows, rate[1])
        fell = rate[0][:, None] * np.minimum(times, turn / SR) + rate[1][:, None] * np.maximum(times - turn / SR, 0.0)
        tail = istft(spectrum * 10.0 ** (-fell / 20.0), fs=SR, nperseg=1024, noverlap=768)[1]
        lead = _n(reverb.BURST_AT_S)
        sides.append(np.concatenate([np.zeros(lead), tail[:n - lead]]))
    return sides[0], sides[1]


def test_the_limit_of_the_ringing_room_stands_between_a_late_turn_and_a_damping_that_stays_shallow():
    for sr in (44100, 48000):
        for centre in (4000.0, 8000.0):
            late = reverb.ringing_fall_db(centre, sr, late_s=0.1) - reverb.ringing_fall_db(centre, sr)
            assert 0.0 < late < reverb.RINGING_NINE_DB - 1.5
            assert reverb.ringing_fall_db(centre, sr, damping=0.0) == pytest.approx(-60.0 * 0.45 / reverb.decay_s(0.3), abs=0.1)
        shallow = reverb.ringing_fall_db(8000.0, sr, damping=0.7) - reverb.ringing_fall_db(8000.0, sr)
        assert shallow > reverb.RINGING_NINE_DB + 1.5
        # The lows go on: damped or not, the law moves them by less than a 10 allows.
        kept = reverb.ringing_fall_db(500.0, sr) - reverb.ringing_fall_db(500.0, sr, damping=0.0)
        assert abs(kept) < 1.5


def _scores_ringing(take, path=INTERNAL):
    return [r.score for r in reverb.judge_ringing(FakeTakes({reverb.RINGING: take}, path))]


def test_the_damping_reaches_a_room_that_rings_and_one_that_waits_for_the_next_note_is_shown():
    assert min(_scores_ringing(_ringing())) == 10.0
    # Through the window a turn may come a tenth of a second late.
    assert min(_scores_ringing(_ringing(late_s=0.1))) >= 9.0
    waits = _scores_ringing(_ringing(damping=0.0))
    assert waits[0] >= 9.0 and max(waits[1:]) < 9.0, waits
    # One that comes, and stays at 0.7.
    assert _scores_ringing(_ringing(damping=0.7))[2] < 9.0
    # A turn that takes the lows with it is not the damping.
    assert _scores_ringing(_ringing(lows=4.0))[0] < 9.0


def test_the_floor_of_a_loop_is_not_taken_for_a_damping_that_stays_shallow():
    def over_a_loop(sides, below_db):
        # The floor of each side, against the tail before the turn.
        was = float(np.sqrt(np.mean(sides[0][_n(0.55):_n(0.65)] ** 2)))
        return [side + was * 10.0 ** (-below_db / 20.0) * np.random.default_rng(31 + i).standard_normal(len(side))
                for i, side in enumerate(sides)]

    assert min(_scores_ringing(over_a_loop(_ringing(), 55.0), UR22)) >= 9.0
    assert max(_scores_ringing(over_a_loop(_ringing(damping=0.0), 55.0), UR22)[1:]) < 9.0
    with pytest.raises(MissingTake, match="hides"):
        _scores_ringing(over_a_loop(_ringing(), 15.0), UR22)


def test_the_damping_is_held_to_its_law_above_and_to_decay_below():
    recordings = {}
    for knob, damping in reverb.DAMPED:
        by_law = reverb.law(0, 0.5, knob, damping, SR)
        total = reverb.decay_take_s(reverb.decay_s(knob))
        recordings[reverb._damped_name(knob, damping)] = _take(_following(by_law, total, 3), _following(by_law, total, 4), total)
    result = _result("2-Damping", FakeTakes({**recordings, reverb.RINGING: _ringing()}))
    above = [r for r in result["readings"] if any(band in r["what"] for band in ("1 kHz", "2 kHz", "4 kHz", "8 kHz"))]
    assert len(above) == 4 * 4 * 2 + 2  # two readings of each band, and the two highs of the turn while the room rings
    for reading in above:
        assert reading["score"] >= 9.0, reading
    # By the engine's law the lows ring as Decay says at any damping.
    kept = _readings(result, "decay 0.3, damping 0.9", "T30 at 500 Hz")
    assert len(kept) == 1
    assert kept[0]["measured"] > 0.93 * reverb.decay_s(0.3) and kept[0]["score"] >= 9.0, kept


@pytest.mark.parametrize("knob, damping", reverb.DAMPED)
def test_a_damping_that_does_nothing_does_not_pass_in_any_of_its_takes(knob, damping):
    recordings = {}
    for k, d in reverb.DAMPED:
        by_law = reverb.law(0, 0.5, k, 0.0 if (k, d) == (knob, damping) else d, SR)
        total = reverb.decay_take_s(reverb.decay_s(k))
        recordings[reverb._damped_name(k, d)] = _take(_following(by_law, total, 3), _following(by_law, total, 4), total)
    result = _result("2-Damping", FakeTakes({**recordings, reverb.RINGING: _ringing()}))
    assert result["objective_score"] < 9.0
    highs = _readings(result, f"decay {knob:g}, damping {damping:g}", "T30 at 8 kHz")
    assert len(highs) == 1 and highs[0]["score"] < 9.0, highs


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
    result = _result("2-Damping", FakeTakes({**recordings, reverb.RINGING: _ringing()}))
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
    calibration = {"ur22_noise_floor_db": audible_rms_db((floor[2] + floor[3]) * 0.5, SR),
                   "ur22_noise_floor_l_db": audible_rms_db(floor[2], SR), "ur22_noise_floor_r_db": audible_rms_db(floor[3], SR)}
    loop = (quiet[0] + floor[0], quiet[1] + floor[1])
    assert _result("5-IdleFloor", FakeTakes({"rev_idle": loop}, UR22, calibration))["objective_score"] >= 9.0
    doubled = (loop[0] + floor[2], loop[1] + floor[3])
    assert _result("5-IdleFloor", FakeTakes({"rev_idle": doubled}, UR22, calibration))["objective_score"] < 9.0
    # What is left on one side, and on one against the other: a tone 5 dB under the floor of a side adds 1.2 dB there. In the mean
    # of both sides the first adds 0.6 dB and the second nothing.
    left_over = 10.0 ** (-85.0 / 20.0) * math.sqrt(2.0) * np.sin(2.0 * np.pi * 1000.0 * np.arange(len(loop[0])) / SR)
    for sides, where in (((left_over, 0.0), "left side"), ((0.0, left_over), "right side"), ((left_over, -left_over), "side;")):
        idle = _result("5-IdleFloor", FakeTakes({"rev_idle": (loop[0] + sides[0], loop[1] + sides[1])}, UR22, calibration))
        assert idle["objective_score"] < 9.0 and where in idle["detail"], idle["detail"]
    check = next(c for c in reverb.CHECKS if c.name == "5-IdleFloor")
    for held in ({}, {**calibration, "ur22_noise_floor_r_db": None}, {**calibration, "ur22_noise_floor_l_db": -200.0}):
        with pytest.raises(MissingTake, match="holds no floor of the UR22 loop"):
            check.judge(FakeTakes({"rev_idle": loop}, UR22, held))


def test_controls_that_glide_pass_and_one_that_jumps_does_not():
    t = np.arange(int(5.5 * SR)) / SR
    sine = 0.3 * np.sin(2.0 * np.pi * 659.255 * t)
    assert _result("6-Turned", FakeTakes({"rev_turned": (sine, sine)}))["objective_score"] == 10.0
    stepped = sine.copy()
    stepped[int(2.0 * SR):] += 0.01
    jumped = _result("6-Turned", FakeTakes({"rev_turned": (stepped, stepped)}))
    assert jumped["objective_score"] < 9.0
    assert _readings(jumped, "decay 0.7 to 0.9")[0]["score"] < 9.0


def _as_it_comes_back(side, path, seed):
    """Over the loop a step is no longer one sample wide: the converters meet it between two samples and round it, and
    the floor of the loop is added. Through the window the engine records as it does without it."""
    if path == INTERNAL:
        return side
    spectrum = np.fft.rfft(side)
    f = np.fft.rfftfreq(len(side), 1.0 / SR)
    late = np.fft.irfft(spectrum * np.exp(-2j * np.pi * f * 0.5 / SR) * (f < 0.46 * SR), len(side))
    return late + 1.5e-5 * np.random.default_rng(seed).standard_normal(len(side))


@pytest.mark.parametrize("path", [INTERNAL, UR22])
@pytest.mark.parametrize("stepped_side", [0, 1])
def test_a_step_of_a_hundredth_on_one_side_fails_wherever_a_control_is_turned(path, stepped_side):
    # Played at half its level, the take has to show a step as well as before.
    t = np.arange(int(5.5 * SR)) / SR
    turn = 2.0 * np.pi * 659.255
    # As in a recording, the room rings up: a tenth of the level where nothing has been turned yet.
    level = 0.1 + 0.9 * np.sin(0.5 * np.pi * np.clip((t - 0.87) / 0.1, 0.0, 1.0)) ** 2
    sides = [0.3 * level * np.sin(turn * t), 0.15 * level * np.sin(turn * t + 1.0)]
    whole = [_as_it_comes_back(side, path, i) for i, side in enumerate(sides)]
    assert _result("6-Turned", FakeTakes({"rev_turned": whole}, path))["objective_score"] == 10.0
    peak, ahead = (0.3, 0.15)[stepped_side], (0.0, 1.0)[stepped_side]
    for (at, *_, label, _place) in reverb.TURNS:
        # One hundredth of the peak where the sine is near its top; one and a half wherever the sine stands.
        for size, angles in ((0.010, (60, 120, 270)), (0.015, range(0, 360, 45))):
            for angle in angles:
                cycles = np.ceil((turn * (at + 0.05) + ahead) / (2.0 * np.pi)) + angle / 360.0
                where = int(round((cycles * 2.0 * np.pi - ahead) / turn * SR))
                stepped = [side.copy() for side in sides]
                stepped[stepped_side][where:] += size * peak
                takes = FakeTakes({"rev_turned": [_as_it_comes_back(x, path, i) for i, x in enumerate(stepped)]}, path)
                result = _result("6-Turned", takes)
                red = [r["what"] for r in result["readings"] if r["score"] < 9.0]
                assert len(red) == 1 and label in red[0] and ("left", "right")[stepped_side] in red[0], (size, angle, red)


def test_a_take_without_a_verdict_is_red_and_the_checks_after_it_still_run():
    from audio_ears.core import checks

    class Plays(AtRest):
        def reset(self):
            pass

        ws_send = staticmethod(lambda _text: None)

    def rounded(_takes):
        raise MissingTake("'one' reaches 0.95")

    def good(_takes):
        return [near("a value", 1.0, 1.0, nine=0.2, ten=0.1, unit="x")]

    two = [checks.Check("1-Rounded", "hard", lambda rig: None, rounded, ("one",)),
           checks.Check("2-Good", "hard", lambda rig: None, good, ("two",))]
    first, second = run_checks(Plays(), {}, two)
    assert first["passed"] is False and first["objective_score"] == 0.0 and not first.get("informational")
    assert first["detail"] == "NO VERDICT: 'one' reaches 0.95" and first["internal_score"] == 0.0
    assert second["passed"] is True and second["objective_score"] == 10.0


@pytest.mark.parametrize("path", [INTERNAL, UR22])
@pytest.mark.parametrize("dead", [0, 1])
def test_a_side_without_the_sine_gets_no_verdict(path, dead):
    t = np.arange(int(5.5 * SR)) / SR
    sides = [0.3 * np.sin(2.0 * np.pi * 659.255 * t) for _ in range(2)]
    sides[dead] *= 0.0
    check = next(c for c in reverb.CHECKS if c.name == "6-Turned")
    with pytest.raises(MissingTake, match=f"no sine on the {('left', 'right')[dead]}"):
        check.judge(FakeTakes({"rev_turned": [_as_it_comes_back(side, path, i) for i, side in enumerate(sides)]}, path))


@pytest.mark.parametrize("side", [0, 1])
def test_a_take_the_output_stage_has_rounded_gets_no_verdict(side):
    t = np.arange(int(5.5 * SR)) / SR
    sides = [0.3 * np.sin(2.0 * np.pi * 659.255 * t) for _ in range(2)]
    sides[side] *= 0.91 / 0.3
    check = next(c for c in reverb.CHECKS if c.name == "6-Turned")
    with pytest.raises(MissingTake, match="output stage"):
        check.judge(FakeTakes({"rev_turned": sides}))


def test_the_sine_under_the_turned_controls_is_played_at_half_its_level():
    sent = {}

    class Listens:
        def set(self, param, value):
            sent[param] = value

        def __getattr__(self, _name):
            return lambda *a, **k: None

    reverb.play_turned(Listens())
    assert sent[reverb.OSC_LEVEL] == 0.5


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


def test_the_burst_lasts_as_long_as_the_decays_take_it_to():
    sent = []

    class Adapter:
        fixture = {}

        def play_plan(self, groups):
            sent.append(groups)

        def note_on(self, note, velocity=100):
            raise AssertionError("the two ends of the burst went out one by one")

        note_off = note_on

    reverb.burst(Rig(Adapter()), time.time() - reverb.BURST_AT_S)
    (on, off), = sent
    assert on == ("on", 0.0, 100, [reverb.NOTE]) and off[0] == "off" and off[3] == [reverb.NOTE]
    assert off[1] == reverb.BURST_S
