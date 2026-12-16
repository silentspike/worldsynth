"""O27: the same sound at 44.1, 48 and 96 kHz.

Internal: the harmonics below 16 kHz against the take at 48 kHz, as
amplitudes in dBFS (independent of the rate), within 0.1 dB (derived from
the band-limited tables' 0.05 dB a partial at two rates). UR22: the
loop's take minus the loop's response at its rate, measured from white
noise in the same run, against the engine's take at the same rate, within
0.1 dB; without a response the comparison is open, not passed.

The loop here is a gentle shelf, different at each rate like the UR22's
converters (measured: -0.15 dB at 2 kHz to +0.05 dB at 14.6 kHz between
96 and 48 kHz).
"""
import numpy as np
import pytest
from scipy.signal import lfilter

from audio_ears.core import ur22_response
from audio_ears.suites.osc_analyzers import OscRateAnalyzer

C7 = 2093.004522404789


def _saw(rate: int, seconds: float = 1.5, gain_db: float = 0.0) -> np.ndarray:
    """A band-limited saw at C7: every harmonic below Nyquist, amplitude 0.5/k."""
    t = np.arange(int(seconds * rate)) / rate
    x = np.zeros_like(t)
    k = 1
    while k * C7 < rate / 2:
        x += (0.5 / k) * np.sin(2 * np.pi * k * C7 * t)
        k += 1
    return (x * 10 ** (gain_db / 20)).astype(np.float32)


def _loop(x: np.ndarray, rate: int, tilt: float) -> np.ndarray:
    """A first-order shelf, 0.8 at DC and rising towards high frequencies with `tilt` (0: flat)."""
    a, c, g = _shelf(rate, tilt)
    return lfilter([g, -g * c], [1.0, -a], np.asarray(x, dtype=np.float64)).astype(np.float32)


def _shelf(rate: int, tilt: float):
    """Pole a, zero c = a (1 - tilt) and the gain g that holds 0.8 at DC."""
    a = np.exp(-2 * np.pi * 4000.0 / rate)
    c = a * (1.0 - tilt)
    return a, c, 0.8 * (1.0 - a) / (1.0 - c)


def _shelf_db(rate: int, tilt: float, f: np.ndarray) -> np.ndarray:
    a, c, g = _shelf(rate, tilt)
    z1 = np.exp(-2j * np.pi * f / rate)
    return 20 * np.log10(np.abs(g * (1 - c * z1) / (1 - a * z1)))


def _noise(rate: int, seconds: float = 3.0) -> np.ndarray:
    return np.random.default_rng(359).standard_normal(int(seconds * rate)).astype(np.float32) * 0.2


def _delayed(x: np.ndarray, samples: float) -> np.ndarray:
    """`x` later by `samples` (a fraction too), zero before it: a phase ramp on a padded spectrum."""
    n = len(x)
    size = 1 << int(np.ceil(np.log2(2 * n)))
    f = np.fft.rfftfreq(size)
    y = np.fft.irfft(np.fft.rfft(np.asarray(x, dtype=np.float64), size) * np.exp(-2j * np.pi * f * samples), size)
    return y[:n].astype(np.float32)


def _analyze(signal, rate, **ctx):
    return OscRateAnalyzer().analyze_and_score(signal, rate, expected_freq=C7, **ctx)


def test_the_loops_response_is_found_from_noise_at_each_rate():
    for rate, tilt in ((44100, 0.0), (48000, 0.01), (96000, 0.03)):
        sent = _noise(rate)
        resp = ur22_response.measure(sent, _loop(sent, rate, tilt), rate)
        f = C7 * np.arange(1, 8)
        expected = _shelf_db(rate, tilt, f)
        found = ur22_response.gain_at(resp, f)
        assert np.all(np.isfinite(found))
        assert np.max(np.abs(found - expected)) < 0.01, (rate, found, expected)
        assert min(resp["coherence"]) > 0.999


def test_the_loops_response_is_found_through_a_delay_of_whole_samples_and_a_fraction():
    rate, tilt = 96000, 0.03
    sent = _noise(rate)
    f = C7 * np.arange(1, 8)
    expected = _shelf_db(rate, tilt, f)
    # The loop's own filter has a phase of its own: what is found is the
    # delay added to it.
    own = ur22_response.measure(sent, _loop(sent, rate, tilt), rate)["delay_samples"]
    for samples in (0.37, 23.37, -4.6):
        received = _delayed(_loop(sent, rate, tilt), samples)
        resp = ur22_response.measure(sent, received, rate)
        assert resp["delay_samples"] - own == pytest.approx(samples, abs=0.02), (resp["delay_samples"], own)
        found = ur22_response.gain_at(resp, f)
        # What is left after the alignment: within a thousandth of a dB at every harmonic.
        assert np.max(np.abs(found - expected)) < 0.002, (samples, found - expected)
    # Not aligned, 23.37 samples cost the bands their coherence: from the
    # second harmonic up the response is not trusted (O27 would be OFFEN)
    # and the first is off by more than ten times what is left above.
    received = _delayed(_loop(sent, rate, tilt), 23.37)
    raw = ur22_response.gain_at(ur22_response.measure(sent, received, rate, align=False), f)
    assert np.isnan(raw[1:]).all(), raw
    assert abs(raw[0] - expected[0]) > 0.01, raw - expected


def test_a_loop_that_turns_the_sign_is_aligned_as_one_that_does_not():
    rate, tilt = 96000, 0.03
    sent = _noise(rate)
    f = C7 * np.arange(1, 8)
    received = _delayed(_loop(sent, rate, tilt), 0.37)
    upright = ur22_response.measure(sent, received, rate)
    turned = ur22_response.measure(sent, -received, rate)
    assert turned["delay_samples"] == pytest.approx(upright["delay_samples"], abs=1e-9)
    assert np.max(np.abs(ur22_response.gain_at(turned, f) - ur22_response.gain_at(upright, f))) < 1e-9
    assert min(turned["coherence"]) > 0.999


def test_a_frequency_whose_band_was_left_out_is_not_read_from_its_neighbours():
    # Around 240 Hz a band of a twelfth of an octave holds fewer than three bins.
    for rate in (44100, 48000, 96000):
        sent = _noise(rate)
        resp = ur22_response.measure(sent, _loop(sent, rate, 0.0), rate)
        have = np.array(resp["freq_hz"])
        left_out = [c for c in ur22_response.band_centres(rate) if have[0] < c < have[-1] and not np.isclose(have, c).any()]
        assert left_out, rate
        assert np.isnan(ur22_response.gain_at(resp, left_out)).all(), (rate, left_out)
        assert np.isfinite(ur22_response.gain_at(resp, [1000.0, C7])).all()


def test_through_the_window_a_missing_take_at_48_khz_is_not_replaced_by_the_internal_one(tmp_path, monkeypatch):
    from audio_ears.suites import oscillators
    saw = _saw(96000)
    np.column_stack([saw, saw]).astype(np.float32).tofile(tmp_path / "ui_osc_sr_96000.f32raw")
    reference = _saw(48000)
    np.column_stack([reference, reference]).astype(np.float32).tofile(tmp_path / "osc_sr_48000.f32raw")
    monkeypatch.setattr(oscillators, "WAV_DIR", tmp_path)
    monkeypatch.setattr(oscillators, "_read_capture_sr", lambda name: 96000 if name.endswith("96000") else 48000)
    result = [{"name": "osc_sr_96000"}]
    oscillators._add_ui_scores(result, {}, {"osc_sr_96000"})
    assert result[0]["ui_score"] is None and result[0]["ui_passed"] is False, result[0]
    assert "no recording through the window of: osc_sr_48000" in result[0]["ui_detail"], result[0]


def test_internal_the_same_saw_at_each_rate_holds_and_0_3_db_more_does_not():
    ref = _saw(48000)
    for rate in (44100, 96000):
        m = _analyze(_saw(rate), rate, ref_signal=ref, ref_sr=48000)
        assert m["rate_harmonic_diff_db"] < 0.001, m["detail"]
        assert m["score"] >= 9, m["detail"]
    # Within what the tables allow: held, and read to the hundredth.
    m = _analyze(_saw(96000, gain_db=0.02), 96000, ref_signal=ref, ref_sr=48000)
    assert m["rate_harmonic_diff_db"] == pytest.approx(0.02, abs=0.002)
    assert m["score"] >= 9, m["detail"]
    m = _analyze(_saw(96000, gain_db=0.3), 96000, ref_signal=ref, ref_sr=48000)
    assert m["rate_harmonic_diff_db"] == pytest.approx(0.3, abs=0.002)
    assert m["score"] <= 5, m["detail"]


def test_internal_a_missing_reference_take_is_a_failure_with_its_reason_not_a_pass():
    for rate in (44100, 96000):
        m = _analyze(_saw(rate), rate, rate_reference=False)
        assert m["rate_harmonic_diff_db"] is None
        assert "FEHLER" in m["detail"] and "48 kHz is missing" in m["detail"], m["detail"]
        assert m["score"] <= 1, m["detail"]
    # The reference take itself compares with nothing and holds.
    m = _analyze(_saw(48000), 48000, rate_reference=True)
    assert m["rate_harmonic_diff_db"] == 0.0
    assert m["score"] >= 9, m["detail"]
    # On the loop's path a missing engine take is a failure too, not OFFEN.
    m = _analyze(_saw(96000), 96000, path="ur22", loop_response=None)
    assert m.get("rate_error") and m["score"] <= 1, m["detail"]


def test_ur22_the_loops_take_corrected_by_its_response_is_the_engines_take():
    rate, tilt = 96000, 0.03
    engine = _saw(rate)
    loop_take = _loop(engine, rate, tilt)
    noise = _noise(rate)
    resp = ur22_response.measure(noise, _loop(noise, rate, tilt), rate)
    m = _analyze(loop_take, rate, path="ur22", ref_signal=engine, ref_sr=rate, loop_response=resp)
    assert m["rate_harmonic_diff_db"] < 0.02, m["detail"]
    assert m["score"] >= 9, m["detail"]
    # Without the correction the same take is several tenths off: what O27
    # measured against the loop's take at 48 kHz.
    flat = {**resp, "gain_db": [0.0] * len(resp["gain_db"])}
    m = _analyze(loop_take, rate, path="ur22", ref_signal=engine, ref_sr=rate, loop_response=flat)
    assert m["rate_harmonic_diff_db"] > 0.1, m["detail"]
    assert m["score"] <= 5, m["detail"]


def test_ur22_a_take_that_is_not_what_the_engine_sent_is_found_through_the_loop():
    # The loop's take alone is louder here. A synth louder at this rate is so in both takes: the internal path finds it.
    rate, tilt = 96000, 0.03
    engine = _saw(rate)
    noise = _noise(rate)
    resp = ur22_response.measure(noise, _loop(noise, rate, tilt), rate)
    # The loop's take of a saw 0.3 dB louder than the engine's capture says.
    m = _analyze(_loop(_saw(rate, gain_db=0.3), rate, tilt), rate, path="ur22",
                 ref_signal=engine, ref_sr=rate, loop_response=resp)
    assert m["rate_harmonic_diff_db"] == pytest.approx(0.3, abs=0.02)
    assert m["score"] <= 5, m["detail"]


def test_ur22_without_a_response_the_comparison_is_open_not_passed():
    rate = 96000
    engine = _saw(rate)
    m = _analyze(engine, rate, path="ur22", ref_signal=engine, ref_sr=rate, loop_response=None)
    assert m["rate_harmonic_diff_db"] is None
    assert "OFFEN (UR22)" in m["detail"]
    # A response whose bands are not coherent (the loop's noise) is not used either.
    noise = _noise(rate)
    resp = ur22_response.measure(noise, _loop(noise, rate, 0.0), rate)
    resp["coherence"] = [0.5] * len(resp["coherence"])
    m = _analyze(engine, rate, path="ur22", ref_signal=engine, ref_sr=rate, loop_response=resp)
    assert m["rate_harmonic_diff_db"] is None
    assert "not trusted" in m["detail"]
