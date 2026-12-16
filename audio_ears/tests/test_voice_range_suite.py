"""The checks of the voice_range suite (#541) judged on recordings made here, end to end.

A small model of a voice that does what #541 specifies writes each check's
recordings as the engine would (digital silence before the note, the note
a few milliseconds after it was sent); the check's own judgement reads them
and has to give at least a 9. The same with the fault each check exists
for (the voice before #541, or a law that is off) has to give less than 9.

Plain asserts: these run under pytest and without it.
"""
import math
import pathlib
import tempfile

import numpy as np

from audio_ears.analyzers.objective import courses as co
from audio_ears.core import capture
from audio_ears.core.checks import INTERNAL, Takes
from audio_ears.core.reading import TARGET, judge
from audio_ears.suites import voice_range as vr

SR = 48000
LATENCY_S = 0.0037   # a command arrives this much after it was sent
LEVEL = 0.2          # the level of a voice at velocity 127


# ── a model of the voice ───────────────────────────────────────────────

def grid(seconds):
    return np.arange(int(round(seconds * SR))) / SR


def at(seconds):
    """The time a note sent `seconds` into the recording sounds."""
    return seconds + LATENCY_S


def tone(t, start, semitones, amp):
    """A sine from `start` (phase 0), its pitch in semitones (MIDI note numbers) and its level, per sample."""
    n0 = int(round(start * SR))
    hz = 440.0 * 2.0 ** ((np.asarray(semitones, dtype=np.float64) - 69.0) / 12.0)
    hz = np.where(np.arange(len(t)) >= n0, hz, 0.0)
    phase = np.cumsum(hz) / SR
    phase -= phase[n0]
    return np.where(np.arange(len(t)) >= n0, amp * np.sin(2.0 * np.pi * phase), 0.0)


def env(t, attack=0.001, decay=0.05, sustain=1.0, release=0.01, events=()):
    """The amplitude envelope of src/dsp/envelope.zig, sample by sample.

    `events`: (seconds, "on" | "again" | "zero" | "off"). "on" starts from
    zero (a new voice), "again" from where it is (mono), "zero" from zero
    while sounding (a voice that restarts as before #541).
    """
    out = np.zeros(len(t))
    todo = sorted((int(round(s * SR)), what) for s, what in events)
    up = 1.0 / max(1.0, attack * SR)
    fall = math.exp(-5.0 / (decay * SR))
    gone = math.exp(-5.0 / (release * SR))
    v, stage, k = 0.0, "idle", 0
    for i in range(len(t)):
        while k < len(todo) and todo[k][0] == i:
            what = todo[k][1]
            if what in ("on", "zero"):
                v, stage = 0.0, "attack"
            elif what == "again":
                stage = "attack"
            elif what == "off" and stage != "idle":
                stage = "release"
            k += 1
        if stage == "attack":
            v += up
            if v >= 1.0:
                v, stage = 1.0, "decay"
        elif stage == "decay":
            v = sustain + (v - sustain) * fall
            if abs(v - sustain) < 1e-4:
                v, stage = sustain, "held"
        elif stage == "release":
            v *= gone
            if v < 1e-4:
                v, stage = 0.0, "idle"
        out[i] = v
    return out


def line(t, changes, glide_s=0.0, curve=0.0):
    """The pitch of one voice through key changes [(seconds, note)], each gliding from where the pitch is."""
    st = np.full(len(t), float(changes[0][1]))
    for when, note in changes[1:]:
        now = float(np.interp(when, t, st))
        after = t >= when
        st[after] = co.glide(t[after] - when, now, note, glide_s, curve) if glide_s > 0 else note
    return st


def svf(x, cutoff):
    from audio_ears.tests.test_voice_range_courses import svf_lowpass
    return svf_lowpass(x, np.broadcast_to(np.asarray(cutoff, dtype=np.float64), x.shape).copy())


class Recordings:
    """Recordings written where the checks read them."""

    def __enter__(self):
        self._dir = tempfile.TemporaryDirectory()
        self._was = capture.WAV_DIR
        capture.WAV_DIR = pathlib.Path(self._dir.name)
        return self

    def __exit__(self, *exc):
        capture.WAV_DIR = self._was
        self._dir.cleanup()

    def write(self, name, x):
        x = np.asarray(x, dtype=np.float32)
        np.stack([x, x], axis=1).tofile(str(capture.WAV_DIR / f"{name}.f32raw"))


def score_of(name):
    check = next(c for c in vr.CHECKS if c.name == name)
    result = judge(check.name, check.gate, check.judge(Takes(INTERNAL, {})))
    return result["objective_score"], result["detail"]


def judged(name, make, fault=None):
    with Recordings() as rec:
        make(rec, fault)
        return score_of(name)


def passes_and_faults_fail(name, make, faults):
    score, detail = judged(name, make)
    assert score >= TARGET, f"{name} along the specification: {score} {detail}"
    for fault in faults:
        bad, bad_detail = judged(name, make, fault)
        assert bad < TARGET, f"{name} with the fault {fault!r} still scores {bad}: {bad_detail}"
    return score


# ── 1, 2: filter envelope ──────────────────────────────────────────────

def fenv_cutoff(t, start, octaves, sustain, fault=None, decay=vr.SWEEP_D):
    e = co.envelope(t - start, vr.SWEEP_A, decay, sustain)
    if fault == "missing":
        return np.full(len(t), vr.SWEEP_CUTOFF_HZ)
    if fault == "linear_hz":
        return vr.SWEEP_CUTOFF_HZ + (vr.SWEEP_CUTOFF_HZ * 2.0 ** octaves - vr.SWEEP_CUTOFF_HZ) * e
    return vr.SWEEP_CUTOFF_HZ * 2.0 ** (octaves * e)


def probe(rec, name, note, hold_s, velocity, cutoff_of):
    t = grid(vr.NOTE_AT_S + hold_s + 0.15)
    start = at(vr.NOTE_AT_S)
    x = tone(t, start, note, LEVEL * velocity / 127.0 * env(t, events=((start, "on"), (start + hold_s, "off"))))
    rec.write(f"{name}_ref", x)
    rec.write(name, svf(x, cutoff_of(t, start)))


def make_fenv_sweep(rec, fault):
    for p in vr.SWEEP_PROBES:
        probe(rec, f"vr_fenv_sweep_{p}", p, 0.5, 100, lambda t, s: fenv_cutoff(t, s, vr.SWEEP_OCTAVES, 0.0, fault))
    for tag, sustain, p in vr.SWEEP_HOLDS:
        t = grid(vr.NOTE_AT_S + 0.75)
        start = at(vr.NOTE_AT_S)
        x = tone(t, start, p, LEVEL * 100 / 127.0 * env(t, events=((start, "on"), (start + 0.6, "off"))))
        rec.write(f"vr_fenv_{tag}_{p}", svf(x, fenv_cutoff(t, start, vr.SWEEP_OCTAVES, sustain, fault, vr.HOLD_DECAY)))


def test_1_the_filter_envelope_sweep():
    passes_and_faults_fail("1-FilterEnvSweep", make_fenv_sweep, ["missing", "linear_hz"])


def make_fenv_velocity(rec, fault):
    for tag, velocity, share, p in vr.FENV_VEL_CASES:
        used = 0.0 if fault == "velocity_ignored" else share
        octaves = vr.SWEEP_OCTAVES * (1.0 - used + used * velocity / 127.0)
        probe(rec, f"vr_fenvvel_{tag}", p, 0.6, velocity, lambda t, s, o=octaves: fenv_cutoff(t, s, o, 1.0))


def test_2_the_velocity_decides_the_filter_envelope():
    passes_and_faults_fail("2-FilterEnvVelocity", make_fenv_velocity, ["velocity_ignored"])


# ── 3: mod envelope to the pitch ───────────────────────────────────────

def make_menv(rec, fault):
    for tag, fall_c, attack_c in (("analog", co.CURVE_C, co.ATTACK_C), ("straight", 0.0, 0.0)):
        t = grid(vr.NOTE_AT_S + vr.MENV_HOLD_S + 0.45)
        start, off = at(vr.NOTE_AT_S), at(vr.NOTE_AT_S + vr.MENV_HOLD_S)
        decay = 0.22 if fault == "decay_long" else vr.MENV_D
        e = co.envelope(t - start, vr.MENV_A, decay, vr.MENV_S, fall_c, attack_c, vr.MENV_R, off - start)
        if fault == "stepped":
            e = co.envelope(np.floor((t - start) * SR / 128.0) * 128.0 / SR, vr.MENV_A, decay, vr.MENV_S, fall_c,
                            attack_c, vr.MENV_R, off - start)
        semis = vr.MENV_NOTE + 12.0 * vr.MENV_AMOUNT * vr.PITCH_CENTS_PER_AMOUNT / 1200.0 * e
        rec.write(f"vr_menv_{tag}", tone(t, start, semis, LEVEL * env(t, release=vr.MENV_AMP_RELEASE,
                                                                   events=((start, "on"), (off, "off")))))


def test_3_the_mod_envelope_moves_the_pitch():
    passes_and_faults_fail("3-ModEnvPitch", make_menv, ["decay_long", "stepped"])


# ── 4, 5, 6: velocity ──────────────────────────────────────────────────

def make_velocity_per_voice(rec, fault):
    for tag, velocities in vr.CHORD_TAKES:
        t = grid(vr.NOTE_AT_S + 0.8)
        starts = (at(vr.NOTE_AT_S), at(vr.NOTE_AT_S + 0.03))
        off = at(vr.NOTE_AT_S + 0.65)
        voices = [tone(t, s, n, LEVEL * v / 127.0 * env(t, events=((s, "on"), (off, "off"))))
                  for s, n, v in zip(starts, vr.CHORD_NOTES, velocities)]
        rec.write(f"vr_velvoice_{tag}_ref", sum(voices))
        cut = [vr.chord_cutoff(velocities[-1] if fault == "last_velocity" else v) for v in velocities]
        rec.write(f"vr_velvoice_{tag}", sum(svf(x, c) for x, c in zip(voices, cut)))


def test_4_each_voice_of_a_chord_has_its_own_velocity():
    passes_and_faults_fail("4-VelocityPerVoice", make_velocity_per_voice, ["last_velocity"])


def make_velocity_curve(rec, fault):
    for tag, curve, share in vr.VEL_CASES:
        if fault == "missing":
            curve, share = 0.0, 1.0
        t = grid(vr.NOTE_AT_S + 1.0)
        x = np.zeros(len(t))
        for on, off, velocity in ((0.0, 0.35, 127), (0.55, 0.9, vr.VEL_SOFT)):
            s = at(vr.NOTE_AT_S + on)
            level = 1.0 - share + share * vr.vel_c(velocity, curve)
            x += tone(t, s, 69, LEVEL * level * env(t, events=((s, "on"), (at(vr.NOTE_AT_S + off), "off"))))
        rec.write(f"vr_velcurve_{tag}", x)


def test_5_the_velocity_curve():
    passes_and_faults_fail("5-VelocityCurve", make_velocity_curve, ["missing"])


def make_hires(rec, fault):
    t = grid(vr.NOTE_AT_S + 3 * 0.55 + 0.1)
    x = np.zeros(len(t))
    for k, (low, _what) in enumerate(vr.HIRES_NOTES):
        s = at(vr.NOTE_AT_S + 0.55 * k)
        fine = 64 / 127.0 if fault == "prefix_ignored" else vr.hires_fine(64, low)
        if fault == "prefix_stays" and low is None:
            fine = vr.hires_fine(64, 127)
        x += tone(t, s, 69, LEVEL * fine ** 4 * env(t, events=((s, "on"), (s + 0.35, "off"))))
    rec.write("vr_hires_velocity", x)


def test_a_level_is_read_without_the_offset_below_it():
    """The softest note of the velocity curve over the analog loop: 440 Hz at -75 dBFS beside an offset of -89 dBFS."""
    rms = 10 ** (-75 / 20)
    tone = math.sqrt(2) * rms * np.sin(2 * np.pi * 440 * np.arange(int(0.23 * 48000)) / 48000)
    for offset in (0.0, 10 ** (-89 / 20), -10 ** (-89 / 20)):
        assert abs(vr.db(vr.amplitude(tone + offset) / (math.sqrt(2) * rms))) < 0.01


def test_6_controller_88_gives_seven_more_bits():
    passes_and_faults_fail("6-HighResVelocity", make_hires, ["prefix_ignored", "prefix_stays"])


# ── 7, 8: glide ────────────────────────────────────────────────────────

def glide_recording(rec, name, low, high, seconds, glide_s, curve, fault=None):
    t = grid(seconds)
    start, second = at(vr.NOTE_AT_S), at(vr.NOTE_AT_S + 0.3)
    low_off, high_off = at(vr.NOTE_AT_S + 0.7), at(seconds - 0.1)
    if fault == "poly":
        x = tone(t, start, low, LEVEL * env(t, events=((start, "on"), (low_off, "off"))))
        x += tone(t, second, high, LEVEL * env(t, events=((second, "on"), (high_off, "off"))))
    else:
        semis = line(t, [(start, low), (second, high)], glide_s, curve)
        x = tone(t, start, semis, LEVEL * env(t, events=((start, "on"), (second, "again"), (high_off, "off"))))
    rec.write(name, x)


def make_glide_time(rec, fault):
    for tag, curve in (("linear", 0.0), ("analog", 1.0)):
        glide_s = 0.12 if fault == "slow" else vr.GLIDE_S
        glide_recording(rec, f"vr_glide_{tag}", 72, 84, vr.NOTE_AT_S + 0.9, glide_s, curve, fault)


def test_7_the_glide_in_its_time():
    passes_and_faults_fail("7-GlideTime", make_glide_time, ["slow", "poly"])


def make_glide_rate(rec, fault):
    for tag, low, high, seconds in vr.GLIDE_RATE_TAKES:
        glide_s = vr.GLIDE_S if fault == "constant_time" else seconds
        glide_recording(rec, f"vr_gliderate_{tag}", low, high, vr.NOTE_AT_S + 1.0, glide_s, 0.0)


def test_8_the_glide_at_a_constant_rate():
    passes_and_faults_fail("8-GlideRate", make_glide_rate, ["constant_time"])


# ── 9, 10: legato, mono, priority ──────────────────────────────────────

def make_legato_mono(rec, fault):
    shape = dict(attack=vr.LEG_A, decay=vr.LEG_D, sustain=vr.LEG_S)
    for tag in ("legato", "mono"):
        t = grid(vr.NOTE_AT_S + 1.3)
        s1, s2, off1, off2 = (at(vr.NOTE_AT_S + d) for d in (0.0, 0.6, 0.7, 1.1))
        if fault == "poly":
            x = tone(t, s1, 72, LEVEL * env(t, release=0.05, events=((s1, "on"), (off1, "off")), **shape))
            x += tone(t, s2, 79, LEVEL * env(t, release=0.05, events=((s2, "on"), (off2, "off")), **shape))
        else:
            again = () if tag == "legato" else ((s2, "zero" if fault == "from_zero" else "again"),)
            level = env(t, release=0.05, events=((s1, "on"), *again, (off2, "off")), **shape)
            x = tone(t, s1, line(t, [(s1, 72), (s2, 79)]), LEVEL * level)
        rec.write(f"vr_{tag}", x)
    t = grid(vr.NOTE_AT_S + 1.4)
    s1, off1, s2, off2 = (at(vr.NOTE_AT_S + d) for d in (0.0, 0.6, 0.7, 1.2))
    if fault == "poly":
        x = tone(t, s1, 72, LEVEL * env(t, release=0.3, events=((s1, "on"), (off1, "off")), **shape))
        x += tone(t, s2, 79, LEVEL * env(t, release=0.3, events=((s2, "on"), (off2, "off")), **shape))
    else:
        level = env(t, release=0.3, events=((s1, "on"), (off1, "off"), (s2, "zero" if fault == "from_zero" else "again"),
                                            (off2, "off")), **shape)
        x = tone(t, s1, line(t, [(s1, 72), (s2, 79)]), LEVEL * level)
    rec.write("vr_mono_ringing", x)


def test_9_legato_goes_on_and_mono_starts_again_from_where_it_is():
    passes_and_faults_fail("9-LegatoMono", make_legato_mono, ["poly", "from_zero"])


def sounding(steps, priority):
    """The key a mono layer plays after each step (None: none held)."""
    held, out = [], []
    for k in steps:
        if k > 0:
            held.append(k)
        else:
            held.remove(-k)
        if not held:
            out.append(None)
        else:
            out.append({vr.LAST: held[-1], vr.LOW: min(held), vr.HIGH: max(held)}[priority])
    return out


def make_priority(rec, fault):
    for tag, priority, steps, _heard in vr.PRIORITY_TAKES:
        t = grid(vr.NOTE_AT_S + len(steps) * vr.STEP_S + 0.15)
        times = [at(vr.NOTE_AT_S + i * vr.STEP_S) for i in range(len(steps))]
        if fault == "poly":
            # Every key sounds from its strike to its release, all at once.
            x = np.zeros(len(t))
            on = {}
            for when, k in zip(times, steps):
                if k > 0:
                    on[k] = when
                else:
                    s = on.pop(-k)
                    x += tone(t, s, -k, LEVEL * env(t, events=((s, "on"), (when, "off"))))
        else:
            keys_now = sounding(steps, priority)
            changes = [(w, n) for w, n in zip(times, keys_now) if n is not None]
            x = tone(t, times[0], line(t, changes), LEVEL * env(t, events=((times[0], "on"), (times[-1], "off"))))
        rec.write(f"vr_priority_{tag}", x)


def test_10_the_key_a_mono_layer_plays():
    passes_and_faults_fail("10-MonoPriority", make_priority, ["poly"])


# ── 11, 12, 13: MPE ────────────────────────────────────────────────────

def mpe_grid():
    t = grid(vr.NOTE_AT_S + vr.MPE_END_S + 0.15)
    start = at(vr.NOTE_AT_S)
    return t, start, start + vr.MPE_FIRST_S, start + vr.MPE_SECOND_S, start + vr.MPE_END_S


def smoothed(t, steps, tau):
    """A value that steps at its times [(seconds, value)], glided with a time constant `tau`."""
    out = np.zeros(len(t))
    v, k = steps[0][1], 1
    a = 1.0 - math.exp(-1.0 / (tau * SR))
    for i, s in enumerate(t):
        while k < len(steps) and s >= steps[k][0]:
            k += 1
        v += (steps[k - 1][1] - v) * a
        out[i] = v
    return out


def make_mpe_bend(rec, fault):
    t, start, first, second, end = mpe_grid()
    bend = vr.mw.bend_semitones(vr.mw.bend_value(vr.MPE_BEND_ST, 48.0), 48.0)
    master = vr.mw.bend_semitones(vr.mw.bend_value(vr.MASTER_BEND_ST, 2.0), 2.0)
    own = bend if fault != "omni" else bend / 48.0 * 2.0
    a_bend = smoothed(t, [(0.0, 0.0), (first, own), (second, own + master)], 0.001)
    b_bend = smoothed(t, [(0.0, 0.0), (first, own if fault == "omni" else 0.0), (second, (own if fault == "omni" else 0.0) + master)], 0.001)
    level = LEVEL * env(t, events=((start, "on"), (end, "off")))
    rec.write("vr_mpe_bend", tone(t, start, vr.MPE_A + a_bend, level) + tone(t, start, vr.MPE_B + b_bend, level))


def test_11_a_member_channel_bends_its_note_alone():
    passes_and_faults_fail("11-MpeBendPerNote", make_mpe_bend, ["omni"])


def make_mpe_pressure(rec, fault):
    t, start, first, second, end = mpe_grid()
    level = LEVEL * env(t, events=((start, "on"), (end, "off")))
    rec.write("vr_mpe_pressure_plain", tone(t, start, vr.MPE_A, level) + tone(t, start, vr.MPE_B, level))
    own = smoothed(t, [(0.0, 0.0), (first, 1.0), (second, vr.OWN_LATER / 127.0)], 0.0025)
    manager = smoothed(t, [(0.0, 0.0), (second, vr.MANAGER_LATER / 127.0)], 0.0025)

    def note_pressure(own, manager):
        if fault == "sum":
            return own + manager
        if fault == "no_floor":
            return own
        return np.maximum(own, manager)

    if fault == "part_bipolar":
        # Before #541: one pressure for the part (the last of any channel), -1 at rest.
        last = smoothed(t, [(0.0, 0.0), (first, 1.0), (second, vr.MANAGER_LATER / 127.0)], 0.0025)
        a = b = 1.0 + (2.0 * last - 1.0)
    else:
        a, b = 1.0 + note_pressure(own, manager), 1.0 + note_pressure(0.0, manager)
    rec.write("vr_mpe_pressure", tone(t, start, vr.MPE_A, level * a) + tone(t, start, vr.MPE_B, level * b))
    poly = smoothed(t, [(0.0, 0.0), (first, 1.0)], 0.0025)
    if fault == "part_bipolar":
        a = b = 1.0 + (2.0 * np.maximum(poly, manager) - 1.0)
    else:
        a, b = 1.0 + note_pressure(poly, manager), 1.0 + note_pressure(0.0, manager)
    rec.write("vr_poly_pressure", tone(t, start, vr.MPE_A, level * a) + tone(t, start, vr.MPE_B, level * b))


def test_12_pressure_raises_its_note_alone():
    passes_and_faults_fail("12-MpePressurePerNote", make_mpe_pressure, ["part_bipolar", "sum", "no_floor"])


def make_mpe_slide(rec, fault):
    t, start, first, second, end = mpe_grid()
    level = LEVEL * env(t, events=((start, "on"), (end, "off")))
    x = smoothed(t, [(0.0, 0.0), (first, 1.0), (second, 0.5)], 0.0025)
    a = 1.0 + vr.SLIDE_AMOUNT * (2.0 * x - 1.0)
    b = a if fault == "global" else 1.0
    rec.write("vr_mpe_slide", tone(t, start, vr.MPE_A, level * a) + tone(t, start, vr.MPE_B, level * b))


def test_13_controller_74_is_its_notes_slide():
    passes_and_faults_fail("13-MpeSlidePerNote", make_mpe_slide, ["global"])


def make_mpe_zone(rec, fault):
    t = grid(vr.NOTE_AT_S + 1.0)
    start = at(vr.NOTE_AT_S)
    zone, off = start + vr.ZONE_AT_S, start + 0.8
    let_go = off if fault == "ignored" else zone
    level = LEVEL * env(t, events=((start, "on"), (let_go, "off")))
    rec.write("vr_mpe_zone", tone(t, start, vr.MPE_A, level) + tone(t, start, vr.MPE_B, level))


def test_18_a_new_zone_lets_every_note_go():
    passes_and_faults_fail("18-MpeZoneRelease", make_mpe_zone, ["ignored"])


# ── 14, 15, 16 ─────────────────────────────────────────────────────────

def make_note_random(rec, fault):
    t = grid(vr.NOTE_AT_S + 0.45 * len(vr.NOTE_SOURCE_KEYS) + 0.1)
    x = np.zeros(len(t))
    for k, key in enumerate(vr.NOTE_SOURCE_KEYS):
        s = at(vr.NOTE_AT_S + 0.45 * k)
        cents = 0.0 if fault == "missing" else 200.0 * max(-1.0, min(1.0, (key - 60) / 60.0))
        x += tone(t, s, key + cents / 100.0, LEVEL * env(t, events=((s, "on"), (s + 0.3, "off"))))
    rec.write("vr_note_source", x)
    t = grid(vr.NOTE_AT_S + 0.32 * vr.RANDOM_NOTES + 0.1)
    x = np.zeros(len(t))
    draws = np.random.default_rng(541).uniform(-1.0, 1.0, vr.RANDOM_NOTES)
    for k, r in enumerate(draws):
        s = at(vr.NOTE_AT_S + 0.32 * k)
        cents = 0.0 if fault == "missing" else 200.0 * r
        x += tone(t, s, 69 + cents / 100.0, LEVEL * env(t, events=((s, "on"), (s + 0.2, "off"))))
    rec.write("vr_random_source", x)


def test_14_the_key_and_a_number_of_its_own_as_sources():
    passes_and_faults_fail("14-NoteRandomSources", make_note_random, ["missing"])


def make_poly_glide(rec, fault):
    for tag in ("always", "legato_only"):
        t = grid(vr.NOTE_AT_S + 1.0)
        s1, off1, s2, off2 = (at(vr.NOTE_AT_S + d) for d in (0.0, 0.3, 0.5, 0.85))
        x = tone(t, s1, 72, LEVEL * env(t, events=((s1, "on"), (off1, "off"))))
        glides = tag == "always" and fault != "no_glide" or (tag == "legato_only" and fault == "glide_anyway")
        semis = line(t, [(s2, 72), (s2, 79)], vr.GLIDE_S, 0.0) if glides else np.full(len(t), 79.0)
        x += tone(t, s2, semis, LEVEL * env(t, events=((s2, "on"), (off2, "off"))))
        rec.write(f"vr_polyglide_{tag}", x)


def test_15_a_new_voice_glides_from_the_key_struck_last():
    passes_and_faults_fail("15-PolyGlide", make_poly_glide, ["no_glide", "glide_anyway"])


def make_keytrack_glide(rec, fault):
    t = grid(vr.NOTE_AT_S + 1.0)
    s1, s2, off1, off2 = (at(vr.NOTE_AT_S + d) for d in (0.0, 0.3, 0.4, 0.85))
    semis = line(t, [(s1, 72), (s2, 84)], vr.TRACK_GLIDE_S, 0.0)
    x = tone(t, s1, semis, LEVEL * env(t, events=((s1, "on"), (s2, "again"), (off2, "off"))))
    tracked = semis if fault != "to_the_key" else np.where(t >= s2, 84.0, 72.0)
    if fault == "no_tracking":
        tracked = np.full(len(t), 72.0)
    rec.write("vr_keytrack_glide", svf(x, vr.TRACK_CUTOFF_HZ * 2.0 ** ((tracked - 60.0) / 12.0)))


def test_16_the_key_tracking_follows_the_gliding_pitch():
    passes_and_faults_fail("16-KeytrackFollowsGlide", make_keytrack_glide, ["to_the_key", "no_tracking"])


# ── 17: no clicks ──────────────────────────────────────────────────────

def make_no_clicks(rec, fault):
    shape = dict(attack=0.01, decay=0.1, sustain=0.6)
    for tag in ("mono", "legato"):
        t = grid(vr.NOTE_AT_S + 1.45)
        ons = [(at(w), n) for w, n, v in vr.CLICK_SEQUENCE if v is not None]
        last_off = at(vr.CLICK_SEQUENCE[-1][0])
        if fault == "poly":
            x = np.zeros(len(t))
            offs = {n: at(w) for w, n, v in vr.CLICK_SEQUENCE if v is None}
            for s, n in ons:
                x += tone(t, s, n, LEVEL * env(t, release=0.01, events=((s, "on"), (offs[n], "off")), **shape))
        else:
            mark = "zero" if fault == "from_zero" else "again"
            again = [] if tag == "legato" else [(s, mark) for s, _n in ons[1:]]
            level = env(t, release=0.01, events=[(ons[0][0], "on"), *again, (last_off, "off")], **shape)
            x = tone(t, ons[0][0], line(t, ons, vr.CLICK_GLIDE_S, 1.0), LEVEL * level)
        rec.write(f"vr_clicks_{tag}", x)
    t = grid(vr.NOTE_AT_S + 0.95)
    s1, off1, s2, off2 = (at(vr.NOTE_AT_S + d) for d in (0.0, 0.3, 0.4, 0.75))
    if fault == "poly":
        x = tone(t, s1, 72, LEVEL * env(t, release=0.2, events=((s1, "on"), (off1, "off")), **shape))
        x += tone(t, s2, 79, LEVEL * env(t, release=0.2, events=((s2, "on"), (off2, "off")), **shape))
    else:
        mark = "zero" if fault == "from_zero" else "again"
        level = env(t, release=0.2, events=((s1, "on"), (off1, "off"), (s2, mark), (off2, "off")), **shape)
        x = tone(t, s1, line(t, [(s1, 72), (s2, 79)], vr.CLICK_GLIDE_S, 1.0), LEVEL * level)
    rec.write("vr_clicks_ringing", x)


def test_17_no_click_where_a_note_follows_a_note():
    passes_and_faults_fail("17-NoClicks", make_no_clicks, ["from_zero", "poly"])


# ── the suite as a whole ───────────────────────────────────────────────

def test_the_suite_names_its_recordings_and_is_in_the_table():
    from audio_ears.suites.table import SUITE_RUNNERS, one_test_of_a_suite
    names = vr.get_result_recording_map()
    measured = {c.name for c in vr.CHECKS if c.not_built is None}
    assert len(vr.CHECKS) == 19 and len(names) == 18 and set(names) == measured
    assert next(c for c in vr.CHECKS if c.name == "19-ClapNoteExpressions").not_built[1] == 541
    assert "vr_fenv_sweep_120_ref" in names["1-FilterEnvSweep"]
    assert SUITE_RUNNERS["voice_range"] == ("suites.voice_range", "run_voice_range_suite")
    assert one_test_of_a_suite("voice_range", "11-MpeBendPerNote") is True
    every = [n for c in vr.CHECKS for n in c.takes]
    assert len(every) == len(set(every)), "two checks write the same recording"


# ── the copy through the UR22, and the plays ───────────────────────────

SPECIFIED = [("1-FilterEnvSweep", make_fenv_sweep), ("2-FilterEnvVelocity", make_fenv_velocity), ("3-ModEnvPitch", make_menv),
             ("4-VelocityPerVoice", make_velocity_per_voice), ("5-VelocityCurve", make_velocity_curve),
             ("6-HighResVelocity", make_hires), ("7-GlideTime", make_glide_time), ("8-GlideRate", make_glide_rate),
             ("9-LegatoMono", make_legato_mono), ("10-MonoPriority", make_priority), ("11-MpeBendPerNote", make_mpe_bend),
             ("12-MpePressurePerNote", make_mpe_pressure), ("13-MpeSlidePerNote", make_mpe_slide),
             ("14-NoteRandomSources", make_note_random), ("15-PolyGlide", make_poly_glide),
             ("16-KeytrackFollowsGlide", make_keytrack_glide), ("17-NoClicks", make_no_clicks),
             ("18-MpeZoneRelease", make_mpe_zone)]


def test_every_check_along_the_specification_holds_on_a_copy_through_the_loop():
    """The UR22 copy as the loop gives it: 0.5 dB down and noise at -90 dBFS (the loop's floor is near -98)."""
    from audio_ears.core.checks import UR22

    def loop_copy(name, sr=SR, calibration=None):
        left, right, sr = capture.load_capture(capture.WAV_DIR / f"{name}.f32raw")
        noise = np.random.default_rng(len(name)).standard_normal((2, len(left))) * 3e-5
        gain = 10.0 ** (-0.5 / 20.0)
        return gain * left + noise[0], gain * right + noise[1], sr

    was = capture.load_ur22_segment
    capture.load_ur22_segment = loop_copy
    try:
        assert {name for name, _ in SPECIFIED} == {c.name for c in vr.CHECKS if c.not_built is None}
        for name, make in SPECIFIED:
            check = next(c for c in vr.CHECKS if c.name == name)
            with Recordings() as rec:
                make(rec, None)
                result = judge(check.name, check.gate, check.judge(Takes(UR22, {})))
            assert result["objective_score"] >= TARGET, (name, result["detail"])
    finally:
        capture.load_ur22_segment = was


def test_the_copy_through_the_loop_is_read_without_the_ringing_of_its_band_pass():
    """15-PolyGlide read 14 cents off 2 ms after the strike through the loop, for an engine
    right to 0.08 (the band-pass rang at the onset). Read with the correction from the
    capture, the copy holds the capture's pitch; a loop that plays 0.2 % high still shows."""
    from audio_ears.core.checks import UR22

    shift = [1.0]

    def loop_copy(name, sr=SR, calibration=None):
        left, right, sr = capture.load_capture(capture.WAV_DIR / f"{name}.f32raw")
        n = len(left)
        at = np.arange(n) * shift[0]
        noise = np.random.default_rng(1).standard_normal((2, n)) * 3e-5
        gain = 10.0 ** (-0.5 / 20.0)
        return (gain * np.interp(at, np.arange(n), left) + noise[0],
                gain * np.interp(at, np.arange(n), right) + noise[1], sr)

    name = "vr_polyglide_always"
    course = lambda t: co.note_hz(72) * 2.0 ** (co.glide(t, 0.0, 7, vr.GLIDE_S, 0.0) / 12.0)
    was = capture.load_ur22_segment
    capture.load_ur22_segment = loop_copy
    try:
        with Recordings() as rec:
            make_poly_glide(rec, None)
            found = {}
            for shift[0] in (1.0, 1.002):
                takes = Takes(UR22, {})
                mono, _ = takes.mono(name)
                start = vr.capture_starts(takes, name)[1]
                banded = co.pitch_against(*co.periods(mono, SR, (300.0, 1200.0)), SR, start, course, 0.002, 0.3)
                read = co.pitch_against(*vr.periods(takes, name, mono, SR, 300.0, 1200.0), SR, start, course, 0.002, 0.3)
                found[shift[0]] = (banded, read)
    finally:
        capture.load_ur22_segment = was
    banded, read = found[1.0]
    # Measured: through the band alone 2.05 cents, corrected 0.29.
    assert abs(banded["worst_ct"]) > 1.5
    assert abs(read["worst_ct"]) < 0.5
    # The loop 0.2 % high (3.5 cents, and the glide 0.2 % early): the mean 6.4 cents off.
    assert found[1.002][1]["mean_ct"] > 3.0


class StandIn:
    """What run_checks needs of the adapter; it notes the controls set and the notes played."""

    def __init__(self):
        self.fixture, self.set, self.notes, self.texts = {}, {}, [], []

    def ws_send(self, text):
        self.texts.append(text)

    def reset(self):
        self.set.clear()

    def set_param(self, pid, value):
        self.set[pid] = value

    def note_on(self, note, velocity=100):
        self.notes.append(("on", note, velocity))

    def note_off(self, note):
        self.notes.append(("off", note))


def test_every_check_plays_without_an_engine_and_a_recording_of_something_else_scores_low():
    """All eighteen that measure played against a stand-in, whose every recording is a plain A4: no check
    breaks off, none passes on it, and the MIDI of the MPE checks goes out on its channels. The one the rig
    cannot play is listed with its reason."""
    import types
    from audio_ears.core import checks, midi_wire, ur22
    from audio_ears.core.checks import run_checks

    frames = []
    adapter = StandIn()

    def record_raw(ws_send, name, seconds):
        tt = grid(seconds)
        x = np.where(tt >= 0.15, 0.2 * np.sin(2 * np.pi * 440.0 * tt), 0.0).astype(np.float32)
        np.stack([x, x], axis=1).tofile(str(capture.WAV_DIR / f"{name}.f32raw"))
        return capture.WAV_DIR / f"{name}.f32raw"

    saved = (capture.record_raw, checks.time, ur22.get_ur22_start_time)
    capture.record_raw = record_raw
    checks.time = types.SimpleNamespace(time=__import__("time").time, sleep=lambda s: None)
    ur22.get_ur22_start_time = lambda: None
    midi_wire.use(midi_wire.MidiWire(frames.append))
    try:
        with Recordings():
            results = vr.run_voice_range_suite(adapter, {})
    finally:
        capture.record_raw, checks.time, ur22.get_ur22_start_time = saved
        midi_wire.use(None)
    assert [r["name"] for r in results] == [c.name for c in vr.CHECKS]
    assert all(r["objective_score"] < TARGET for r in results), [(r["name"], r["objective_score"]) for r in results]
    assert results[-1]["informational"] is True and "CLAP host" in results[-1]["not_run"]
    sent = [bytes(b ^ f[2:6][i % 4] for i, b in enumerate(f[6:])) for f in frames]
    assert vr.mw.note_on(2, vr.MPE_A, 100) in sent and vr.mw.note_on(3, vr.MPE_B, 100) in sent
    assert vr.mw.pitch_bend(2, 8704) in sent and vr.mw.pitch_bend(1, vr.mw.bend_value(1.0, 2.0)) in sent
    assert vr.mw.channel_pressure(2, 127) in sent and vr.mw.poly_pressure(1, vr.MPE_A, 127) in sent
    assert vr.mw.channel_pressure(1, vr.MANAGER_LATER) in sent and bytes([0xB0, 6, vr.ZONE_MEMBERS]) in sent
    assert vr.mw.control(2, 74, 127) in sent and vr.mw.velocity_prefix(1, 127) in sent
    # The zone set before each of the four MPE checks, changed once in 18 and set back after it.
    assert sent.count(bytes([0xB0, 100, 6])) == 6
    # The controls of #541 were set on their numbers, and every note was let go.
    assert adapter.set.get(vr.VOICE_MODE) is not None and adapter.set.get(vr.MPE_ON) is not None
    held = {}
    for event in adapter.notes:
        held[event[1]] = held.get(event[1], 0) + (1 if event[0] == "on" else -1)
    assert all(v == 0 for v in held.values()), held
    assert adapter.texts.count('{"cmd": "midi_panic"}') == 18
