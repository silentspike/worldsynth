"""The model of the output stage against what its code says of itself, and the step measure under it."""
import numpy as np
import pytest

from audio_ears.analyzers.objective import output_stage_model as stage
from audio_ears.analyzers.objective.transient import swept_without_step

SR = 48000


def test_the_curve_is_straight_to_the_knee_and_never_reaches_its_ceiling():
    assert stage.knee_curve(0.5) == 0.5 and stage.knee_curve(-0.9) == -0.9
    # Smooth at the knee: the tanh sets off like the straight line (output_stage.zig:276-277).
    assert (stage.knee_curve(0.9 + 1e-4) - 0.9) / 1e-4 == pytest.approx(1.0, abs=1e-4)
    assert stage.knee_curve(100.0) <= stage.CEILING and stage.knee_curve(-100.0) == -stage.knee_curve(100.0)


def test_the_partials_of_the_curve():
    under = stage.curve_partials(0.8)
    assert under[1] == pytest.approx(0.8, abs=1e-12)
    assert np.abs(under[2:]).max() < 1e-12
    # Far over the knee the curve is a square of 0.97: 4/pi of it, and a third of that on the third partial.
    far = stage.curve_partials(100.0)
    assert far[1] == pytest.approx(4 / np.pi * 0.97, rel=0.005)
    assert far[3] / far[1] == pytest.approx(1 / 3, rel=0.02)
    assert np.abs(far[2::2]).max() < 1e-9  # an odd curve makes no even partials
    # The more it is driven, the more it distorts.
    thd = [10 * np.log10(np.sum(stage.curve_partials(a)[2:] ** 2) / stage.curve_partials(a)[1] ** 2)
           for a in (1.0, 1.41, 2.0, 4.0)]
    assert thd == sorted(thd)


def test_the_half_band_filters_pass_to_20_khz_and_stop_from_28():
    # As halfband.zig measures them: flat to 1e-6 dB, -3.01 dB in the middle, deep in the stop band.
    passed = stage.halfband_response(stage.FIRST, np.linspace(10.0, 20000.0, 400), 96000.0)
    assert np.abs(20 * np.log10(np.abs(passed))).max() < 1e-4
    assert 20 * np.log10(abs(stage.halfband_response(stage.FIRST, 24000.0, 96000.0))) == pytest.approx(-3.0103, abs=1e-3)
    stopped = stage.halfband_response(stage.FIRST, np.linspace(28000.0, 48000.0, 400), 96000.0)
    assert 20 * np.log10(np.abs(stopped)).max() < -110.0
    second = stage.halfband_response(stage.SECOND, np.linspace(10.0, 24000.0, 400), 192000.0)
    assert np.abs(20 * np.log10(np.abs(second))).max() < 1e-4


def test_the_last_filter_down_passes_to_20_khz_and_stops_from_half_the_rate():
    # As band_edge.zig measures it, at 44.1 kHz.
    passed = stage.band_edge_response(np.linspace(10.0, 20000.0, 400), 88200.0)
    assert np.abs(20 * np.log10(np.abs(passed))).max() < 0.002
    stopped = stage.band_edge_response(np.linspace(22050.0, 44100.0, 400), 88200.0)
    assert 20 * np.log10(np.abs(stopped)).max() < -89.0


def test_the_stage_is_5_8_samples_late_and_flat_to_20_khz():
    # What a low tone waits, worked out from the poles: an all-pass section (c2 + c1 z + z^2) / (1 + c1 z + c2 z^2)
    # 2 (1 - c2) / (1 + c1 + c2) samples of its own rate, one pole p (1 + p) / (1 - p), half the sum of two
    # branches their mean.
    def halfband(coefficients):
        branches = [sum(2.0 * (1.0 - a) / (1.0 + a) for a in branch) for branch in coefficients]
        return 0.5 * (branches[0] + branches[1] + 1.0)

    edge = 0.5 * ((1.0 + stage.EDGE_POLE) / (1.0 - stage.EDGE_POLE)
                  + sum(2.0 * (1.0 - c2[k]) / (1.0 + c1[k] + c2[k]) for c1, c2 in stage.EDGE_SECTIONS for k in (0, 1)))
    # Up through three filters, down through two of them and the band edge, and the two lifts and the line, three
    # samples at eight times the rate.
    late = ((halfband(stage.FIRST) + edge) / 2.0 + 2.0 * halfband(stage.SECOND) / 4.0
            + 2.0 * halfband(stage.THIRD) / 8.0 + 3.0 / 8.0)
    assert late == pytest.approx(5.8, abs=0.05)  # what output_stage.zig's STAGE_SAMPLES counts as six
    assert stage.stage_delay_samples(100.0) == pytest.approx(late, abs=0.001)
    # Up and down the first filter alone are 3.68 samples (halfband.zig:198).
    first = stage.halfband_response(stage.FIRST, 100.0, 96000.0) ** 2
    assert -np.angle(first) / (2 * np.pi * 100.0 / SR) == pytest.approx(3.676, abs=0.01)
    level = 20 * np.log10(np.abs(stage.stage_response(np.linspace(20.0, 20000.0, 500))))
    assert np.abs(level).max() < 0.01


def test_an_even_blend_with_the_late_stage_notches_where_it_is_half_a_period_late():
    notch = stage.blend_notch_hz()
    assert notch == pytest.approx(0.5 * SR / stage.stage_delay_samples(notch), rel=1e-3)
    # At the notch the tone all but vanishes while the stage fades in; at C7 it dips
    # by about 3 dB; under a low tone the blend is not heard.
    assert stage.blend_dip_db(notch) > 15.0
    assert 2.0 < stage.blend_dip_db(2093.0) < 4.0
    assert 2.0 < stage.blend_dip_db(2093.0, entering=False) < 4.0
    assert stage.blend_dip_db(220.0) < 0.05


def test_the_fade_is_nine_tenths_in_after_8_ms():
    through = stage.fade_through(int(0.03 * SR))
    # Two lowpasses of 2 ms stepped every 16 samples (output_stage.zig:66-68): 0.914 after 24 steps.
    assert through[383] == pytest.approx(0.9142, abs=1e-3)
    assert through[0] < 0.002 and np.all(np.diff(through) >= 0.0)
    leaving = stage.fade_through(int(0.03 * SR), entering=False)
    assert leaving[383] == pytest.approx(1.0 - 0.9142, abs=1e-3)


def test_the_limiter_holds_a_peak_then_lets_it_go():
    levels = np.concatenate([np.full(10, 1.2), np.full(int(0.2 * SR), 0.5)])
    gain = stage.limiter_gain(levels, SR)
    assert gain[0] == pytest.approx(stage.LIMIT / 1.2)
    # Held for 960 samples after the last peak, then let go.
    assert gain[969] == pytest.approx(gain[11], abs=1e-15)
    assert gain[972] > gain[969]
    assert np.all(np.diff(gain[10:]) >= 0.0)
    assert gain[-1] > 0.9999
    # The counter test: what never gets over the limit is never turned down.
    assert np.all(stage.limiter_gain(np.full(1000, 0.98), SR) == 1.0)


def test_the_limiter_turns_down_over_the_samples_before_a_peak():
    levels = np.concatenate([np.full(100, 1.0), np.full(100, 1.5)])
    gain = stage.limiter_gain(levels, SR)
    low, high = stage.LIMIT / 1.5, stage.LIMIT / 1.0
    # The first sample at 1.5 and all behind it leave at its own gain, the one nine before it does not know of it.
    assert gain[100:] == pytest.approx(low, abs=1e-12) and gain[91] == pytest.approx(high, abs=1e-12)
    # In between it comes down in equal steps; in one step it bends the wave between two samples.
    assert np.diff(gain[91:100]) == pytest.approx((low - high) / stage.GLIDE, abs=1e-12)
    assert np.all(gain * levels <= stage.LIMIT + 1e-12)


def test_the_way_back_after_a_drop_is_marked_where_hold_release_and_rise_put_it():
    # A sine at 9956 Hz: what the curve makes above it is filtered away.
    hz = 440.0 * 2 ** ((123 - 69) / 12)
    assert stage.stage_tone(1.5, hz)["harmonics"].tolist() == [1, 2]
    top = stage.amplitude_for_peak(1.1, hz)
    assert stage.stage_tone(top, hz)["peak"] == pytest.approx(1.1, rel=1e-6)
    held = stage.recovery_marks(20 * np.log10(stage.drop_envelope(1.5, 0.95, hz)), SR)
    assert held["depth"] == pytest.approx(20 * np.log10(stage.stage_tone(1.5, hz)["peak"] / stage.LIMIT), abs=0.05)
    tenth_ms = (held["tenth"] - held["fall"]) / SR * 1000
    half_ms = (held["half"] - held["fall"]) / SR * 1000
    assert 18.0 < tenth_ms < 30.0 and half_ms > tenth_ms
    # The counter test: a limiter without a hold comes back at once.
    no_hold = stage.recovery_marks(20 * np.log10(stage.drop_envelope(1.5, 0.95, hz, hold_s=0.0)), SR)
    assert (no_hold["tenth"] - no_hold["fall"]) / SR * 1000 < 14.0


def test_a_steady_tone_through_the_stage():
    # Under the knee: what went in, at the stage's own level.
    quiet = stage.stage_tone(0.8, 220.0)
    assert quiet["gain"] == 1.0 and abs(quiet["level_db"]) < 0.001
    # A high tone far over full scale: only its fundamental is left, turned down by what is over.
    high = stage.stage_tone(4.0, 9956.0)
    assert high["peak"] == pytest.approx(high["partials"][0], rel=1e-6)
    assert high["peak"] * high["gain"] == pytest.approx(stage.LIMIT)
    # A low tone keeps its partials up to 20 kHz and the THD of the curve.
    low = stage.stage_tone(2.0, 220.0)
    assert stage.model_thd_db(low, 20000.0) == pytest.approx(
        10 * np.log10(np.sum(stage.curve_partials(2.0)[2:91] ** 2) / stage.curve_partials(2.0)[1] ** 2), abs=0.05)


def _in_and_out(step_db=None, seconds=1.6, hz=220.0):
    """A held sine under the knee, lifted over it for half a second, through a stage that comes in late and fades."""
    t = np.arange(int(seconds * SR)) / SR
    up = np.clip((t - 0.3) / 0.02, 0.0, 1.0)
    down = np.clip((t - 0.8) / 0.005, 0.0, 1.0)
    level = 0.8 + 0.13 * (up * up * (3 - 2 * up)) * (1 - down * down * (3 - 2 * down))
    direct = level * np.sin(2 * np.pi * hz * t)
    g = complex(stage.stage_response(hz))
    late = level * abs(g) * np.sin(2 * np.pi * hz * t + np.angle(g))
    over = np.nonzero(np.abs(direct) > stage.KNEE)[0]
    came, last = int(over[0]), int(over[-1])
    leaves = last + int(stage.STAY_S * SR)
    through = np.zeros(len(t))
    through[came:leaves] = stage.fade_through(leaves - came)
    through[leaves:] = stage.fade_through(len(t) - leaves, entering=False)
    out = direct + through * (late - direct)
    if step_db is not None:
        out[came:] += 10 ** (step_db / 20) * 0.93
    return out


def test_the_stage_coming_in_and_going_out_bends_the_tone_no_more_than_it_bends():
    assert swept_without_step(_in_and_out(), SR)["worst"] <= 1.15


def test_a_step_40_db_under_the_tone_where_the_stage_comes_in_is_found():
    # The counter test of the measure the suite judges the stage's coming and going by.
    found = swept_without_step(_in_and_out(step_db=-40.0), SR)
    assert found["worst"] > 5.0
    assert found["at_s"] == pytest.approx(0.312, abs=0.01)


@pytest.mark.parametrize("rate", [44100.0, 48000.0, 96000.0])
def test_the_codes_taps_leave_the_partials_where_the_curve_puts_them(rate):
    for hz in (987.77, 2093.0, 4186.0, 6271.9):
        for over_db in (1.0, 3.0, 6.0, 12.0):
            amplitude = 10.0 ** (over_db / 20.0)
            off = (stage.model_thd_db(stage.stage_tone(amplitude, hz, rate), 20000.0)
                   - stage.model_thd_db(stage.ideal_tone(amplitude, hz, rate), 20000.0))
            assert abs(off) < 0.01, (hz, over_db, off)
