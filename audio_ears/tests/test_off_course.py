"""A step of one hundredth of the peak is found in a held note, whatever edges and steady movement the note has."""
import numpy as np
import pytest

from audio_ears.analyzers.off_course import off_course, off_stairs, own_pitch

SR = 48000
C4 = 261.6256
T = np.arange(3 * SR) / SR
WAY = np.clip((T - 0.2) / 2.6, 0.0, 1.0)


def partials(f0, amplitude, phase=lambda k: 0.0, top=21000.0):
    return sum(amplitude(k) * np.sin(2 * np.pi * k * f0 * T + phase(k)) for k in range(1, int(top / f0) + 1))


def saw(f0):
    return partials(f0, lambda k: 1.0 / k)


def pulse(f0, width):
    return saw(f0) - partials(f0, lambda k: 1.0 / k, lambda k: -2 * np.pi * k * width)


NOTES = {
    "saw": lambda f: saw(f), "square": lambda f: pulse(f, 0.5),
    "level moved": lambda f: saw(f) * (0.1 + 0.9 * WAY), "width moved": lambda f: pulse(f, 0.1 + 0.8 * ALL_THROUGH),
    "10 cent beside": lambda f: saw(f) + saw(f * 2 ** (10 / 1200)), "30 cent beside": lambda f: saw(f) + saw(f * 2 ** (30 / 1200)),
}


ALL_THROUGH = T / T[-1]


def jump(x, at_s, share=0.01):
    x, at = x.copy(), int(at_s * SR)
    x[at:at + 400] += share * np.max(np.abs(x)) * np.exp(-np.arange(400) / 40.0)
    return x


@pytest.mark.parametrize("f0", [C4 / 2, C4, 2 * C4])
@pytest.mark.parametrize("note", NOTES)
def test_a_note_alone_reads_less_than_half_of_what_a_step_does(note, f0):
    x = NOTES[note](f0)
    alone = off_course(x, SR, f0 * 1.0003)["worst"]
    stepped = [off_course(jump(x, at_s), SR, f0 * 1.0003) for at_s in (0.61, 1.1003, 1.5507, 1.9, 2.333)]
    assert alone <= 0.005
    assert min(found["worst"] for found in stepped) >= 0.007
    assert all(abs(found["at_s"] - at_s) < 0.01 + 2 / f0 for found, at_s in zip(stepped, (0.61, 1.1003, 1.5507, 1.9, 2.333)))


@pytest.mark.parametrize("f0", [C4 / 2, C4, 2 * C4])
@pytest.mark.parametrize("note", ["saw", "square", "level moved"])
@pytest.mark.parametrize("samples", [1, 5])
def test_one_wrong_sample_is_found_where_the_wave_stands_still(samples, note, f0):
    x = NOTES[note](f0)
    assert off_course(x, SR, f0)["spike"] <= 0.005
    for at in (29311, 52817, 74435, 112003):
        y = x.copy()
        y[at:at + samples] += 0.01 * np.max(np.abs(x))
        found = off_course(y, SR, f0)
        assert found["spike"] >= 0.007 and abs(found["spike_at_s"] - at / SR) < 0.01, (at, found)


def test_what_cannot_be_read_gives_no_figure():
    """Why these are refused: read all the same, a clean note is over the limit."""
    setting_off = pulse(C4 / 2, 0.1 + 0.8 * WAY)  # a width that sets off at once, 0.2 s into the note
    read = off_course(setting_off, SR, C4 / 2)
    assert read["worst"] > 0.005 and abs(read["at_s"] - 0.2) < 0.02 and read["spike"] > 0.005
    beside = NOTES["10 cent beside"](C4)
    assert off_course(beside, SR, C4)["spike"] > 0.005
    sub = saw(C4) + 0.5 * saw(C4 / 2)
    assert off_course(sub, SR, C4)["worst"] > 0.005

    for found in (off_course(setting_off, SR, C4 / 2, moved=True), off_course(sub, SR, C4, beside="others")):
        assert found["worst"] is None and found["spike"] is None and found["why"]
    found = off_course(beside, SR, C4, beside="voices")
    assert found["worst"] <= 0.005 and found["spike"] is None and found["why"]
    with pytest.raises(ValueError):
        off_course(beside, SR, C4, beside="voice")


def test_a_take_tells_what_sounds_beside_its_note_and_is_not_passed_by_a_measure_that_cannot_read_it():
    from dataclasses import replace

    from audio_ears.suites.osc_analyzers import get_osc_analyzer_for_group
    from audio_ears.suites.osc_test_registry import RECORDINGS
    from audio_ears.suites.oscillators import _build_context, _held_with
    held = RECORDINGS["osc_quantize_click"]
    assert _held_with("osc_quantize_click", held) == ("", False)
    for put, beside in (({"osc2_level": 0.5}, "others"), ({"sub_level": 0.5}, "others"), ({"noise_level": 0.1}, "others"),
                        ({"osc1_uni_count": 4, "osc1_uni_detune": 10}, "voices"),
                        ({"osc1_uni_count": 4, "osc1_uni_detune": 50}, "others")):
        assert _held_with("osc_quantize_click", replace(held, extra_setup={**held.extra_setup, **put}))[0] == beside, put
    assert _held_with("osc_quantize_sweep", RECORDINGS["osc_quantize_sweep"])[1]
    assert _held_with("osc_motion_pwm", RECORDINGS["osc_motion_pwm"])[1]

    analyzer, context = get_osc_analyzer_for_group(held.group), _build_context("osc_quantize_click")
    for held_with in (("others", False), ("voices", False), ("", True)):
        judged = analyzer.analyze(0.2 * saw(context["held_hz"]), SR, **{**context, "held_with": held_with})
        assert analyzer.score(judged) < 9 and "not applicable" in judged["detail"], judged


def test_a_larger_step_reads_larger():
    x = saw(C4)
    small, large = (off_course(jump(x, 1.1003, share), SR, C4)["worst"] for share in (0.02, 0.2))
    assert 7.0 < large / small < 13.0


def test_the_pitch_is_found_beside_the_guess():
    assert own_pitch(saw(C4 * 1.002), SR, C4) == pytest.approx(C4 * 1.002, rel=1e-5)


def test_nothing_is_not_a_clean_note():
    assert off_course(np.zeros(SR), SR, C4)["worst"] == float("inf")


STAIRS = 54.4  # of the take: the quantize warp at 0.8


def stairs(f0=C4):
    """The saw the engine plays with its phase held on stairs, every sample at the height of its stair."""
    stair = np.floor((T * f0 % 1.0) * STAIRS)
    return 0.2 * (2.0 * stair / STAIRS - 1.0)


# The stairs are wanted (a lo-fi warp) and their edges fall on whole samples: the comb over whole periods cannot read them.
def test_held_stairs_are_no_step_and_the_comb_cannot_read_them():
    x = stairs()
    assert off_course(x, SR, C4)["worst"] > 0.05
    for begin in (0, 37, 91, 1234):  # wherever in a period the take begins
        assert off_stairs(x[begin:], SR, C4 * 1.0003, STAIRS)["worst"] <= 0.005, begin


# The stairs of the engine's own take at 0.8, as a share of its peak. A saw band-limited at its edge: the first lies in the
# middle, the last, 0.4 of a stair wide, stands highest. Even stairs do not mislead the search, these do.
PLAYED = np.array([
    0.0, -0.9234, -0.8684, -0.8037, -0.7968, -0.759, -0.711, -0.6917, -0.6551, -0.6121, -0.5885, -0.5522, -0.5116, -0.486,
    -0.4497, -0.4105, -0.3837, -0.3474, -0.3091, -0.2815, -0.2452, -0.2075, -0.1795, -0.143, -0.1058, -0.0775, -0.0409, -0.004,
    0.0243, 0.0613, 0.0979, 0.1262, 0.1634, 0.1999, 0.2279, 0.2656, 0.3019, 0.3294, 0.3679, 0.4041, 0.4308, 0.4702,
    0.5064, 0.5318, 0.5728, 0.6091, 0.6321, 0.6758, 0.7124, 0.7304, 0.7801, 0.8185, 0.8195, 0.8935, 1.0,
])


def held_from(begin, sr=SR):
    """The height of each stair, and the stair of each sample of a take that starts `begin` of a period in."""
    return 0.17 * PLAYED, np.floor((C4 * np.arange(int(1.2 * sr)) / sr + begin) % 1.0 * STAIRS).astype(int)


# A period that is taken to begin one whole stair off is wrong at the last stair alone. The search took it so for some
# beginnings of a take, 58/60 among them, and the sound note read 10.65 %.
@pytest.mark.parametrize("sr", [44_100, 48_000])
@pytest.mark.parametrize("begin", [0.0, 0.137, 0.5, 58 / 60])
def test_the_period_is_found_wherever_the_take_begins(sr, begin):
    height, stair = held_from(begin, sr)
    assert off_stairs(height[stair], sr, C4, STAIRS)["worst"] <= 0.0005


@pytest.mark.parametrize("sr", [44_100, 48_000])
@pytest.mark.parametrize("wrong", ["a sample one percent up", "one percent down", "the height of the stair before", "of the first stair"])
def test_a_fault_in_the_last_and_shortest_stair_is_found(sr, wrong):
    """It is 1.35 samples wide: a whole sample allowed at each edge covered it, and the height of a stair beside it passed."""
    height, stair = held_from(0.137, sr)
    x, starts = height[stair], np.flatnonzero(np.diff((stair == 54).astype(int)) == 1) + 1
    for at in starts[(starts > sr // 2)][:12]:
        until = at + (2 if stair[at + 1] == 54 else 1)
        y = x.copy()
        if "percent" in wrong:
            y[at] += 0.0017 if "up" in wrong else -0.0017
        else:
            y[at:until] = height[53 if "before" in wrong else 0]
        assert off_stairs(y, sr, C4, STAIRS)["worst"] > 0.0075, at


@pytest.mark.parametrize("by", [1, -1])
def test_a_lasting_step_of_exactly_one_stair_is_found(by):
    """Every later sample lies on a stair there is, the one beside its own."""
    x = stairs()
    x[74435:] += by * 0.4 / STAIRS
    found = off_stairs(x, SR, C4, STAIRS)
    assert found["worst"] > 0.03 and abs(found["at_s"] - 74435 / SR) < 1.5, found


@pytest.mark.parametrize("by", [1, -1])
def test_one_sample_on_the_stair_beside_is_found_in_the_middle_of_its_own(by):
    x = stairs()
    edges = np.flatnonzero(np.diff(x))
    middles = [int(a) + 2 for a, b in zip(edges[:-1], edges[1:]) if b - a == 4 and 60000 < a < 61000]
    assert len(middles) >= 5
    for at in middles[:5]:
        y = x.copy()
        y[at] += by * 0.4 / STAIRS
        found = off_stairs(y, SR, C4, STAIRS)
        assert found["worst"] > 0.03 and found["at_s"] == at / SR, (at, found)


@pytest.mark.parametrize("by", [0.01, -0.01])
def test_a_step_and_a_spike_of_one_percent_are_found_on_stairs(by):
    x = stairs()
    for until in (None, 74436):
        y = x.copy()
        y[74435:until] += by * np.max(np.abs(x))
        assert off_stairs(y, SR, C4, STAIRS)["worst"] >= 0.0075


@pytest.mark.parametrize("f0, count", [(65.4064, 4), (65.4064, 8), (32.7032, 30.2)])
def test_long_stairs_are_clean_as_well(f0, count):
    """184 samples a stair: their beginning is found to a part of a sample, not of a stair."""
    phase = (f0 * np.arange(int(1.6 * SR)) / SR + 0.137) % 1.0
    x = 0.4 * np.sin(2 * np.pi * np.floor(phase * count) / count + 0.3)
    assert off_stairs(x, SR, f0 * 1.0002, count)["worst"] <= 0.0025
    x[40021:] += 0.004
    assert off_stairs(x, SR, f0, count)["worst"] > 0.008


@pytest.mark.parametrize("wrong", [np.nan, np.inf])
def test_a_take_that_holds_what_is_no_number_is_not_clean(wrong):
    x = stairs()
    x[40000] = wrong
    assert off_stairs(x, SR, C4, STAIRS)["worst"] == float("inf")
    assert off_course(x, SR, C4)["worst"] == off_course(x, SR, C4)["spike"] == float("inf")


def test_nothing_is_not_a_clean_flight_of_stairs():
    assert off_stairs(np.zeros(SR), SR, C4, STAIRS)["worst"] == float("inf")


def test_the_quantize_take_is_judged_by_its_stairs():
    from audio_ears.suites.osc_analyzers import get_osc_analyzer_for_group
    from audio_ears.suites.osc_test_registry import RECORDINGS
    from audio_ears.suites.oscillators import _build_context
    analyzer = get_osc_analyzer_for_group(RECORDINGS["osc_quantize_click"].group)
    context = _build_context("osc_quantize_click")
    assert context["held_stairs"] == pytest.approx(STAIRS)
    x = stairs(context["held_hz"])
    alone = analyzer.analyze(x, SR, **context)
    assert analyzer.score(alone) == 10 and "stair" in alone["detail"], alone["detail"]
    x[74435:] += 0.01 * np.max(np.abs(x))
    assert analyzer.score(analyzer.analyze(x, SR, **context)) <= 8


@pytest.mark.parametrize("take", ["osc_perf_cpu", "osc_perf_quality_ultra"])
def test_the_takes_of_one_held_note_are_red_at_a_step_or_a_spike_of_one_percent(take):
    from audio_ears.suites.osc_analyzers import get_osc_analyzer_for_group
    from audio_ears.suites.osc_test_registry import RECORDINGS
    from audio_ears.suites.oscillators import _build_context
    analyzer, context = get_osc_analyzer_for_group(RECORDINGS[take].group), _build_context(take)
    x = 0.2 * saw(context["held_hz"])
    alone = analyzer.analyze(x, SR, **context)
    stepped = analyzer.analyze(jump(x, 1.5507), SR, **context)
    y = x.copy()
    y[74435] += 0.01 * np.max(np.abs(x))
    spiked = analyzer.analyze(y, SR, **context)
    assert analyzer.score(alone) == 10, alone["detail"]
    assert analyzer.score(stepped) <= 8 and "at 1.55" in stepped["detail"], stepped["detail"]
    assert analyzer.score(spiked) <= 8 and "at 1.55" in spiked["detail"], spiked["detail"]


def test_sixteen_notes_are_not_asked_for_a_middle_they_do_not_have():
    from audio_ears.suites.oscillators import _build_context
    assert "held_hz" not in _build_context("osc_perf_16voice") and "held_hz" not in _build_context("osc_perf_denormal")
