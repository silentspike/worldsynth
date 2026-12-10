"""The courses of #541 and how a recording is held against them, on signals made here.

Each measurement is shown to read a signal that follows its course as on
it, and one that does not (the fault a check exists for) as off by much
more than the check allows. Plain asserts: these run under pytest and
without it.
"""
import math

import numpy as np

from audio_ears.analyzers.objective import courses as co
from audio_ears.core import midi_wire as mw
from audio_ears.suites import voice_range as vr

SR = 48000


def sine(hz_of_t, seconds, amp_of_t=lambda t: np.full_like(t, 0.25), pre=0.1, noise=0.0, seed=3):
    """A sine that begins at `pre` (digital silence before), its pitch and level along their courses."""
    n0, n = int(pre * SR), int((pre + seconds) * SR)
    t = (np.arange(n) - n0) / SR
    f = np.where(t >= 0, hz_of_t(np.maximum(t, 0.0)), 0.0)
    phase = np.cumsum(f) / SR
    phase -= phase[n0]
    x = np.where(t >= 0, amp_of_t(t) * np.sin(2.0 * np.pi * phase), 0.0)
    if noise:
        x = x + noise * np.random.default_rng(seed).standard_normal(n)
    return x, n0


def svf_lowpass(x, cutoff):
    """The engine's SVF low-pass (src/dsp/filter.zig, k = 2 at resonance 0), its cutoff sample by sample."""
    z1 = z2 = 0.0
    out = np.empty_like(x)
    g = np.tan(np.pi * np.minimum(cutoff, 0.499 * SR) / SR)
    for i in range(len(x)):
        a1 = 1.0 / (1.0 + g[i] * (g[i] + 2.0))
        a2 = g[i] * a1
        v3 = x[i] - z2
        v1 = a1 * z1 + a2 * v3
        v2 = z2 + a2 * z1 + g[i] * a2 * v3
        z1, z2 = 2.0 * v1 - z1, 2.0 * v2 - z2
        out[i] = v2
    return out


# ── the closed form ────────────────────────────────────────────────────

def test_the_analog_attack_is_the_charge_of_a_capacitor_towards_one_and_a_half():
    x = np.linspace(0.0, 1.0, 101)
    assert np.max(np.abs(co.segment(x, co.ATTACK_C) - 1.5 * (1.0 - 3.0 ** -x))) < 1e-12
    assert np.max(np.abs(co.segment_inverse(co.segment(x, 5.0), 5.0) - x)) < 1e-9
    # A straight line for c = 0.
    assert np.max(np.abs(co.segment(x, 0.0) - x)) == 0.0


def test_an_envelope_arrives_at_its_sustain_and_releases_the_rest_of_the_way():
    a, d, s, r = 0.1, 0.2, 0.25, 0.3
    assert float(co.envelope(a, a, d, s)) == 1.0
    assert abs(float(co.envelope(a + d, a, d, s)) - s) < 1e-12
    # Let go at 0.7 s: the release starts where the envelope is and ends at zero after the rest.
    rest = co.release_rest(s, r)
    assert abs(rest - r * (1.0 - float(co.segment_inverse(0.75, 5.0)))) < 1e-12
    assert abs(rest - 0.21803) < 1e-4
    assert abs(float(co.envelope(0.7, a, d, s, release=r, released_at=0.7)) - s) < 1e-12
    assert abs(float(co.envelope(0.7 + rest, a, d, s, release=r, released_at=0.7))) < 1e-12
    # A release over the whole time from the level, the law it is not, is a different course.
    t = 0.7 + np.linspace(0.0, rest, 50)
    full = s * (1.0 - co.segment((t - 0.7) / r, 5.0))
    assert np.max(np.abs(co.envelope(t, a, d, s, release=r, released_at=0.7) - full)) > 0.003


def test_a_glide_goes_from_its_start_to_its_end_in_its_time_along_its_curve():
    t = np.array([-0.01, 0.0, 0.05, 0.1, 0.2])
    assert np.allclose(co.glide(t, 0.0, 12.0, 0.1, 0.0), [0.0, 0.0, 6.0, 12.0, 12.0])
    analog = co.glide(t, 0.0, 12.0, 0.1, 1.0)
    assert analog[1] == 0.0 and abs(analog[3] - 12.0) < 1e-12 and analog[2] > 10.0


# ── where a sound starts ───────────────────────────────────────────────

def test_the_first_sample_of_a_note_is_found_after_digital_silence():
    x, n0 = sine(lambda t: np.full_like(t, 440.0), 0.3)
    # The first sample of the note is sin(0) = 0: the next one is the first heard.
    assert co.first_sound(x, SR) == n0 + 1
    second, m0 = sine(lambda t: np.full_like(t, 440.0), 0.2, pre=0.15)
    both = np.concatenate([x, second])
    assert co.sound_starts(both, SR) == [n0 + 1, len(x) + m0 + 1]
    assert co.first_sound(np.zeros(1000), SR) is None


# ── pitch ──────────────────────────────────────────────────────────────

ENV = dict(attack=0.1, decay=0.2, sustain=0.25)


def menv_course(decay=0.2):
    return lambda t: 440.0 * 2.0 ** co.envelope(t, 0.1, decay, 0.25, release=0.3, released_at=0.7)


def test_a_pitch_along_its_course_is_read_to_a_cent_and_a_decay_ten_percent_long_is_far_off():
    for noise in (0.0, 3e-5):
        x, n0 = sine(menv_course(), 1.2, noise=noise)
        edges, hz = co.periods(x, SR, (200.0, 2000.0) if noise else None)
        for lo, hi in ((0.005, 0.1), (0.1, 0.3), (0.31, 0.69), (0.7, 0.95)):
            found = co.pitch_against(edges, hz, SR, n0, menv_course(), lo, hi)
            assert found["count"] > 30 and abs(found["worst_ct"]) < 1.5, (noise, lo, found)
    x, n0 = sine(menv_course(decay=0.22), 1.2)
    edges, hz = co.periods(x, SR)
    assert abs(co.pitch_against(edges, hz, SR, n0, menv_course(), 0.1, 0.3)["worst_ct"]) > 20.0
    # A course stepped a block at a time is off as well.
    stepped = lambda t: menv_course()(np.floor(t * SR / 128.0) * 128.0 / SR)
    x, n0 = sine(stepped, 1.2)
    edges, hz = co.periods(x, SR)
    assert abs(co.pitch_against(edges, hz, SR, n0, menv_course(), 0.1, 0.3)["worst_ct"]) > 20.0


def test_a_stretch_without_a_period_is_no_measurement():
    found = co.pitch_against(np.array([0.0, 100.0]), np.array([480.0]), SR, 0, lambda t: np.full_like(t, 480.0), 1.0, 2.0)
    assert found["count"] == 0 and math.isnan(found["worst_ct"])


def test_the_notes_heard_one_after_the_other_are_found_and_two_at_once_are_none():
    seq = [72, 79, 76, 79, 72]
    hz_of_t = lambda t: np.array([co.note_hz(n) for n in seq])[np.minimum((t / 0.3).astype(int), len(seq) - 1)]
    x, _ = sine(hz_of_t, 1.5)
    edges, hz = co.periods(x, SR)
    assert [h["note"] for h in co.steady_notes(edges, hz, SR)] == seq
    t = np.arange(int(1.0 * SR)) / SR
    chord = 0.2 * np.sin(2 * np.pi * co.note_hz(72) * t) + 0.2 * np.sin(2 * np.pi * co.note_hz(79) * t)
    edges, hz = co.periods(chord, SR)
    assert co.steady_notes(edges, hz, SR) == []


def test_a_crossing_of_a_level_is_placed_between_two_periods():
    edges = np.array([0.0, 100.0, 200.0, 300.0])
    assert co.crossing_time(edges, np.array([0.0, 1.0, 2.0]), SR, 1.5) == (150.0 + 250.0) / 2.0 / SR
    assert math.isnan(co.crossing_time(edges, np.array([0.0, 1.0, 2.0]), SR, 5.0))


# ── level ──────────────────────────────────────────────────────────────

def test_two_tones_of_a_chord_are_told_apart_and_a_fit_beside_them_finds_little():
    t = np.arange(int(0.4 * SR)) / SR
    x = 0.1 * np.sin(2 * np.pi * 1046.5 * t + 0.3) + 0.03 * np.sin(2 * np.pi * 1480.0 * t + 1.1)
    a, b = co.tone_amplitudes(x, SR, [1046.5, 1480.0])
    assert abs(a - 0.1) < 1e-9 and abs(b - 0.03) < 1e-9
    assert co.tone_amplitudes(x, SR, [1100.0])[0] < 0.005
    assert abs(co.refined_hz(x, SR, 1046.5, (900.0, 1250.0)) - 1046.5) < 0.01


def test_the_level_of_each_period_holds_over_a_change_of_pitch_and_shows_a_restart():
    flat = lambda t: 0.25 * np.where(t < 0.05, t / 0.05, 0.5)
    step = lambda t: np.where(t < 0.3, co.note_hz(72), co.note_hz(79))
    x, n0 = sine(step, 0.6, flat)
    edges, _hz = co.periods(x, SR)
    amp = co.period_amplitudes(x, edges)
    middle = ((edges[:-1] + edges[1:]) / 2.0 - n0) / SR
    pick = (middle > 0.1) & (middle < 0.55)
    assert np.max(np.abs(20 * np.log10(amp[pick] / 0.125))) < 0.1
    from_zero = lambda t: 0.25 * np.where(t < 0.3, np.where(t < 0.05, t / 0.05, 0.5), np.minimum(1.0, (t - 0.3) / 0.05))
    x, n0 = sine(step, 0.6, from_zero)
    edges, _hz = co.periods(x, SR)
    amp = co.period_amplitudes(x, edges)
    middle = ((edges[:-1] + edges[1:]) / 2.0 - n0) / SR
    assert np.nanmin(amp[(middle > 0.3) & (middle < 0.32)]) < 0.06


# ── cutoff ─────────────────────────────────────────────────────────────

def test_the_cutoff_a_level_names_is_the_cutoff_the_level_came_from():
    for fc in (150.0, 1131.4, 6400.0):
        for tone in (1046.5, 8372.0):
            gain = co.svf_lowpass_gain(tone, fc, SR)
            if gain < 0.99:
                assert abs(float(co.svf_lowpass_cutoff(gain, tone, SR)) / fc - 1.0) < 1e-9


def fenv_course(curve=1.0, decay=0.3, octaves=True):
    if octaves:
        return lambda t: 200.0 * 2.0 ** (5.0 * co.envelope(t, 0.001, decay, 0.0, 5.0 * curve))
    return lambda t: 200.0 + 6200.0 * co.envelope(t, 0.001, decay, 0.0, 5.0 * curve)


def sweep_worst(course, probes=(96, 120)):
    worst = 0.0
    for p in probes:
        x, n0 = sine(lambda t: np.full_like(t, co.note_hz(p)), 0.45, lambda t: 0.25 * np.clip(t / 0.001, 0.0, 1.0))
        y = svf_lowpass(x, course(np.maximum((np.arange(len(x)) - n0) / SR, 0.0)))
        found = co.cutoff_against(y, 0.25, SR, co.note_hz(p), n0, fenv_course(), 0.002, 0.301)
        assert found["count"] > 100
        worst = max(worst, abs(found["worst_oct"]))
    return worst


def test_a_filter_envelope_along_its_course_is_read_to_a_hundredth_of_an_octave():
    assert sweep_worst(fenv_course()) < 0.01


def test_a_filter_envelope_off_its_course_is_read_as_off():
    assert sweep_worst(fenv_course(octaves=False)) > 1.0      # in Hz, not in octaves
    assert sweep_worst(fenv_course(curve=0.0)) > 1.0          # straight where it should bend
    assert sweep_worst(fenv_course(decay=0.33)) > 0.1         # 10 % too long


# ── clicks ─────────────────────────────────────────────────────────────

def test_a_level_started_again_from_zero_is_a_click_and_from_where_it_is_none():
    gliding = lambda t: co.note_hz(72) * 2.0 ** (co.glide(t - 0.3, 0.0, 7.0, 0.03, 1.0) / 12.0)
    from_level = lambda t: 0.25 * np.where(t < 0.3, np.where(t < 0.01, t / 0.01, 0.6), np.minimum(1.0, 0.6 + (t - 0.3) / 0.01))
    from_zero = lambda t: 0.25 * np.where(t < 0.3, np.where(t < 0.01, t / 0.01, 0.6), np.minimum(1.0, (t - 0.3) / 0.01))
    # Clean, as the capture (its 10: -65 dB), and with noise at -90 dBFS, as the loop (its 10: -60 dB).
    for noise, ten in ((0.0, -65.0), (3e-5, -60.0)):
        x, n0 = sine(gliding, 0.7, from_level, noise=noise)
        assert co.hf_peak_db(x, SR, n0 + 2400, n0 + 28800) < ten
        x, n0 = sine(gliding, 0.7, from_zero, noise=noise)
        assert co.hf_peak_db(x, SR, n0 + 2400, n0 + 28800) > -45.0
    # A phase that starts again.
    x, n0 = sine(lambda t: np.full_like(t, co.note_hz(72)), 0.7)
    x[n0 + int(0.3 * SR):] *= -1.0
    assert co.hf_peak_db(x, SR, n0 + 2400, n0 + 28800) > -45.0


# ── MIDI to the engine ─────────────────────────────────────────────────

def unmask(frame: bytes) -> bytes:
    assert frame[0] == 0x82 and frame[1] & 0x80
    length, mask = frame[1] & 0x7F, frame[2:6]
    return bytes(b ^ mask[i % 4] for i, b in enumerate(frame[6:6 + length]))


def test_midi_goes_out_as_the_bytes_of_a_device_on_its_channel():
    assert mw.note_on(2, 60, 100) == bytes([0x91, 60, 100])
    assert mw.note_off(16, 60) == bytes([0x8F, 60, 0])
    assert mw.channel_pressure(3, 127) == bytes([0xD2, 127])
    assert mw.poly_pressure(1, 60, 64) == bytes([0xA0, 60, 64])
    assert mw.pitch_bend(2, 8704) == bytes([0xE1, 8704 & 0x7F, 8704 >> 7])
    assert mw.velocity_prefix(1, 127) == bytes([0xB0, 88, 127])
    assert mw.mpe_configuration(1, 15) == [bytes([0xB0, 101, 0]), bytes([0xB0, 100, 6]), bytes([0xB0, 6, 15]),
                                           bytes([0xB0, 101, 127]), bytes([0xB0, 100, 127])]
    for message in (mw.note_on(2, 60, 100), mw.channel_pressure(3, 127)):
        assert unmask(mw.frame(message)) == message
    sent = []
    mw.MidiWire(sent.append).send(mw.note_on(2, 60, 100), mw.mpe_configuration(1, 15))
    assert [unmask(f) for f in sent] == [mw.note_on(2, 60, 100)] + mw.mpe_configuration(1, 15)
    for bad in (lambda: mw.note_on(0, 60, 1), lambda: mw.note_on(17, 60, 1), lambda: mw.control(1, 128, 0),
                lambda: mw.frame(b"{}")):
        try:
            bad()
        except ValueError:
            continue
        raise AssertionError("not refused")


def test_a_bend_is_written_and_read_as_the_engine_reads_fourteen_bits():
    assert mw.bend_value(3.0, 48.0) == 8704
    assert abs(mw.bend_semitones(8704, 48.0) - 3.0) < 0.001
    assert mw.bend_value(1.0, 2.0) == 8192 + 4096 and mw.bend_value(-2.0, 2.0) == 0 and mw.bend_value(2.0, 2.0) == 16383
    assert mw.bend_semitones(0, 2.0) == -2.0 and mw.bend_semitones(16383, 2.0) == 2.0


def _gliding_sine(sr, phase, from_note, seconds=0.5, onset_s=0.1):
    """An ideal sine gliding from `from_note` to G5 in vr.GLIDE_S, with the suite's attack, struck at `onset_s`."""
    t = (np.arange(int(seconds * sr)) - int(onset_s * sr)) / sr
    course = lambda u: co.note_hz(from_note) * 2.0 ** (co.glide(u, 0.0, 79 - from_note, vr.GLIDE_S, 0.0) / 12.0)
    ph = phase + np.cumsum(np.where(t < 0, 0.0, course(np.maximum(t, 0.0)))) / sr
    env = np.clip(t / vr.ATTACK_S, 0.0, 1.0)
    return np.sin(2 * np.pi * ph) * env, int(onset_s * sr)


def test_the_poly_glide_measure_starts_where_it_has_settled_after_the_attack():
    sr = 48000
    course = lambda u: co.note_hz(72) * 2.0 ** (co.glide(u, 0.0, 7, vr.GLIDE_S, 0.0) / 12.0)
    judged, early = 0.0, 0.0
    for phase in np.linspace(0.0, 1.0, 16, endpoint=False):
        x, onset = _gliding_sine(sr, phase, 72)
        edges, hz = co.periods(x, sr, (300.0, 1200.0))
        judged = max(judged, abs(co.pitch_against(edges, hz, sr, onset, course, vr.ATTACK_S + vr.MEASURE_SETTLE_S, 0.3)["worst_ct"]))
        early = max(early, abs(co.pitch_against(edges, hz, sr, onset, course, 0.002, 0.3)["worst_ct"]))
    assert judged < 2.0  # the ideal glide, as judged: under the ten of 2 ct
    assert early > 9.0  # from 2 ms the attack's period was in it


def test_the_poly_glide_measure_still_finds_a_glide_from_the_wrong_key():
    sr = 48000
    course = lambda u: co.note_hz(72) * 2.0 ** (co.glide(u, 0.0, 7, vr.GLIDE_S, 0.0) / 12.0)
    x, onset = _gliding_sine(sr, 0.3, 73)  # from C#5, not C5
    edges, hz = co.periods(x, sr, (300.0, 1200.0))
    assert abs(co.pitch_against(edges, hz, sr, onset, course, vr.ATTACK_S + vr.MEASURE_SETTLE_S, 0.3)["worst_ct"]) > 50.0
