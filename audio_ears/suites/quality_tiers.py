"""The quality tiers: less folds back at High and Ultra, and nothing else changes.

What a tier does (src/dsp/quality.zig): the wave warps of oscillator 1
(fold, clip, bitcrush) of the analog, wavetable and phase distortion
oscillators run at 1x (Eco), 2x (High) or 4x (Ultra), and the distortion
effect takes the tier for its own oversampling. A note keeps the tier it
started with; its oscillators come out as late as oscillator 1 through the
oversampler (0, 23 or 34 samples), so that oscillator 1 is heard with the
rest.

So it is measured: what folds back of a high, bright, folded saw at each
tier, against what a tier promises (the engine writes that promise down for
the distortion only: distortion.zig promise_db, and it is the same control);
the partials and the loudness of a folded saw at High and Ultra against Eco;
oscillator 1 through the oversampler against oscillator 2 beside it, in
time and level; a note held while the tier is switched; and a warp switched
on and off under a held note (#545).

Until 2026-11-25 the aliasing was measured on a sine at Ultra alone against
a limit set just under what it read, the "LUFS" was an RMS, and the spectra
of Eco and Ultra were compared by a correlation of linear magnitudes that
the strong partials decide (audit of the sound sources, H1, H10, N2).
"""
from __future__ import annotations

import math

import numpy as np

from ..analyzers.objective.echoes import burst_onset
from ..analyzers.objective.harmonics import between_harmonics, folded_partial
from ..analyzers.objective.loudness import loudness_lufs
from ..analyzers.objective.partials import harmonic_levels_db, left_right_change
from ..analyzers.objective.pitch import fundamental_hz
from ..analyzers.objective.transient import turned_without_step
from ..core.checks import UR22, Check, Rig, Takes, recording_map, run_checks
from ..core.reading import Reading, at_least, at_most, near
from ..core.transport import TransportAdapter

ENGINE = "src/engine/engine.zig"
OVERSAMPLING = "src/dsp/utilities/oversampling.zig"
WARP_EDGES = "src/dsp/warp_edges.zig"
BLEP = "src/dsp/blep.zig"
# The rate of the generator of warp_edges.zig at each tier (factor_of).
EDGE_RATE = {"eco": "one time", "high": "twice", "ultra": "four times"}

# ParamIDs (src/engine/param.zig).
OSC1_ENGINE, OSC1_LEVEL, OSC1_PAN = 10, 13, 14
OSC2_ENGINE, OSC2_LEVEL, OSC2_PAN = 15, 18, 19
FILTER_BYPASS = 28
ENV_ATTACK, ENV_DECAY, ENV_SUSTAIN, ENV_RELEASE = 40, 41, 42, 43
DIST_DRIVE, DIST_MIX, DIST_TONE, DIST_MODE = 71, 72, 73, 82
WARP_MODE, WARP_AMOUNT = 140, 141
TIER = 195

WAVE_SINE, WAVE_SAW = 0, 1
WARP_FOLD = 7  # the wave warps are modes 7 to 9: fold, clip, bitcrush (engine.zig, decode_warp_slot)
DIST_TUBE = 0
VELOCITY = 127

# Each tier and what folds back of a tone, at most, against what is heard of
# it (distortion.zig, promise_db: "50 dB down is hard to find under such a
# tone, 60 dB is not found, and 75 dB is what the highest rates give").
TIERS = {"eco": (0, -50.0), "high": (1, -60.0), "ultra": (2, -75.0)}

C4, A4, A6, C7 = 60, 69, 93, 96
LEAD_S = 0.3
SETTLE_S = 0.5
TAIL_S = 0.3
TONE_S = 2.9  # 2^17 samples and a little: the finest spectrum between the harmonics (harmonics.py)


def _note_hz(note: int) -> float:
    return 440.0 * 2.0 ** ((note - 69) / 12.0)


def prepare(rig: Rig) -> None:
    """Oscillator 1 a saw straight to the output: no filter, the envelope open at once and held at 1."""
    rig.set(OSC1_ENGINE, WAVE_SAW)
    rig.set(FILTER_BYPASS, 1)
    rig.set(ENV_ATTACK, 0.001)
    rig.set(ENV_DECAY, 0.05)
    rig.set(ENV_SUSTAIN, 1.0)
    rig.set(ENV_RELEASE, 0.01)
    rig.settle(0.3)


def hold(rig: Rig, name: str, seconds: float, note: int, during=None) -> None:
    """A take that holds `note` for `seconds` after it has settled; `during(started)` follows the strike."""
    def strike(started: float) -> None:
        rig.at(started, LEAD_S)
        rig.note_on(note, VELOCITY)
        if during is not None:
            during(started)

    try:
        rig.record(name, LEAD_S + SETTLE_S + seconds + TAIL_S, during=strike, from_onset=True)
    finally:
        rig.note_off(note)
    rig.settle(0.15)


def _at_tier(rig: Rig, tier: str) -> None:
    # A note keeps the tier it starts with: set before the key.
    rig.set(TIER, TIERS[tier][0])
    rig.settle(0.1)


def _onset(signal: np.ndarray, sr: int) -> int:
    return burst_onset(signal, sr, rel_threshold=1e-3)


def piece(signal: np.ndarray, sr: int, seconds: float, onset: int | None = None) -> np.ndarray:
    """`seconds` of the held note, SETTLE_S after its onset."""
    start = (_onset(signal, sr) if onset is None else onset) + int(SETTLE_S * sr)
    wanted = int(seconds * sr)
    if start + wanted > len(signal):
        raise ValueError(f"the take holds {(len(signal) - start) / sr:.2f} s of the settled note, {seconds:g} s wanted")
    return signal[start:start + wanted]


def _unmeasured(what: str, error: Exception, where: str) -> Reading:
    """A reading that could not be taken: a test without its value is no pass."""
    return near(what, math.nan, 0.0, nine=1.0, ten=0.1, unit="", where=where, hint=str(error))


# ── 1: what folds back at each tier ─────────────────────────────────────

# A saw at C7 folded hard (sin(3.5 pi s)). The fold runs on the naive saw,
# and the jumps at the saw's return (of the value, and of the bend) get
# their band-limited residuals (warp_edges.zig, #530); what is left at the
# rate of the engine is the jump of the fourth derivative, which is why High
# and Ultra run the generator at twice and four times the rate. Until
# 2026-11-26 the fold ran on the saw of the mip table, whose reset, some 30
# microseconds long, swept through seven half turns of the fold: the largest
# line lay 17 dB under the strongest partial at Eco and 33 dB at High. A
# folded sine makes little above 40 kHz (Bessel terms of an index of 11) and
# leaves High and Ultra alike; it stays on the oversampled pass.
ALIAS_NOTE = C7
ALIAS_FOLD = 0.7
# A tier better than the one below by the step between their promises
# (10 dB from Eco to High, 15 from High to Ultra) is better as promised; 5 dB
# more is a 10.
STEP_NINE = {"high": 10.0, "ultra": 15.0}


def _alias_take(tier: str) -> str:
    return f"qt_alias_{tier}"


def play_alias(rig: Rig) -> None:
    rig.set(WARP_MODE, WARP_FOLD)
    rig.set(WARP_AMOUNT, ALIAS_FOLD)
    for tier in TIERS:
        _at_tier(rig, tier)
        hold(rig, _alias_take(tier), TONE_S, ALIAS_NOTE)


def judge_alias(takes: Takes) -> list[Reading]:
    readings = []
    sums = {}
    for tier, (_value, promise) in TIERS.items():
        where = (f"{WARP_EDGES} (the fold on the naive saw; the generator at {EDGE_RATE[tier]} the rate at this tier) "
                 f"and {BLEP} (SyncBlep: the residuals of a step, a ramp and a curve)")
        try:
            mono, sr = takes.mono(_alias_take(tier))
            lines = between_harmonics(piece(mono, sr, TONE_S), sr, _note_hz(ALIAS_NOTE))
        except ValueError as error:
            readings.append(_unmeasured(f"{tier}: what folds back", error, where))
            continue
        sums[tier] = lines["sum_db"]
        folded = folded_partial(lines["at_hz"], lines["f0_hz"], sr)
        source = (f"the largest line at {lines['at_hz']:.0f} Hz" +
                  (f" is partial {folded} folded back ({folded * lines['f0_hz'] / 1000:.1f} kHz)" if folded else ""))
        # The promise is the 9; ten decibels better is a 10, five over the
        # UR22, whose own noise between the harmonics is about 85 dB under
        # this tone.
        better = takes.limit(10.0, 5.0)
        readings.append(at_most(
            f"{tier}: all that folds back below 20 kHz, under the harmonics", lines["sum_db"],
            nine=promise, ten=promise - better, unit="dB", where=where,
            hint=f"a tier promises {promise:g} dB (distortion.zig promise_db); {source}"))
        readings.append(at_least(
            f"{tier}: the largest line between the harmonics, under the strongest", lines["distance_db"],
            nine=-promise, ten=-promise + better, unit="dB", where=where, hint=source))
    for lower, upper in (("eco", "high"), ("high", "ultra")):
        # A tier that keeps the promise of the one above already leaves it
        # nothing to be better at.
        if lower in sums and upper in sums and sums[lower] > TIERS[upper][1]:
            readings.append(at_least(
                f"{upper} against {lower}: less folded back", sums[lower] - sums[upper],
                nine=STEP_NINE[upper], ten=STEP_NINE[upper] + 5.0, unit="dB",
                where=f"{ENGINE} (os_latency_of: the rate of each tier) and {OVERSAMPLING}",
                hint="a higher tier that folds back as much as the one below costs time and gives nothing"))
    return readings


# ── 2: the same sound at every tier ─────────────────────────────────────

# A saw at C4 folded gently: at Eco what folds back from below 200 kHz lies 16 Hz and more off
# the partials (48 kHz over 261.6 Hz is 183.47), so each partial is read
# clean at every tier.
SAME_NOTE = C4
SAME_FOLD = 0.3
PARTIALS_TOP_HZ = 10000.0
# Partials further under the strongest are not heard beside it (spectrum.py, PARTIALS_FLOOR_DB).
PARTIALS_FLOOR_DB = 60.0
# The half-band filters are flat to 1e-4 below 18 kHz: a partial or the
# loudness 0.1 dB off is no filter of theirs, and half the smallest
# difference of level heard in an A/B.
SAME_NINE, SAME_TEN = (0.1, 0.15), (0.02, 0.05)


def _same_take(tier: str) -> str:
    return f"qt_same_{tier}"


def play_same(rig: Rig) -> None:
    rig.set(WARP_MODE, WARP_FOLD)
    rig.set(WARP_AMOUNT, SAME_FOLD)
    for tier in TIERS:
        _at_tier(rig, tier)
        hold(rig, _same_take(tier), TONE_S, SAME_NOTE)


def judge_same(takes: Takes) -> list[Reading]:
    pieces = {}
    where = f"{ENGINE} (align_oscillators: the warped oscillator 1 takes the place of the dry one in the mix)"
    try:
        for tier in TIERS:
            left, right, sr = takes.stereo(_same_take(tier))
            at = _onset(0.5 * (left + right), sr)
            pieces[tier] = (piece(left, sr, TONE_S, at), piece(right, sr, TONE_S, at))
        mono = 0.5 * (pieces["eco"][0] + pieces["eco"][1])
        found = fundamental_hz(mono, sr, _note_hz(SAME_NOTE))
        if found["hz"] <= 0.0:
            raise ValueError(f"no note near {_note_hz(SAME_NOTE):.1f} Hz at Eco")
        f0 = found["hz"]
        levels = {tier: harmonic_levels_db(0.5 * (l + r), sr, f0, PARTIALS_TOP_HZ) for tier, (l, r) in pieces.items()}
        loudness = {tier: loudness_lufs(sides, sr) for tier, sides in pieces.items()}
    except ValueError as error:
        return [_unmeasured("the same sound at every tier", error, where)]
    heard = levels["eco"] >= levels["eco"].max() - PARTIALS_FLOOR_DB
    readings = []
    for tier in ("high", "ultra"):
        moved = np.where(heard, levels[tier] - levels["eco"], 0.0)
        worst = int(np.argmax(np.abs(moved)))
        readings.append(near(
            f"{tier} against Eco: partial {worst + 1} ({(worst + 1) * f0:.0f} Hz), the one that moved most up to "
            f"{PARTIALS_TOP_HZ / 1000:g} kHz", float(moved[worst]), 0.0,
            nine=takes.limit(*SAME_NINE), ten=takes.limit(*SAME_TEN), unit="dB",
            where=f"{OVERSAMPLING} (the pass band of the half-band filters) and {where}",
            hint="a tier is to change what folds back and nothing else (quality.zig)"))
        readings.append(near(
            f"{tier} against Eco: loudness (BS.1770)", loudness[tier] - loudness["eco"], 0.0,
            nine=takes.limit(*SAME_NINE), ten=takes.limit(*SAME_TEN), unit="dB", where=where))
    return readings


# ── 3: oscillator 1 through the oversampler beside oscillator 2 ─────────

# Oscillator 1 hard left, oscillator 2 hard right, the same saw at the same
# pitch. A fold of 0.001 (as good as none, 88 dB under the wave) takes
# oscillator 1 through the oversampler at High and Ultra. How the two lie
# against each other at Eco is the reference: they start at phases of their
# own (voice_manager.zig, fixed_phase_for has a salt for each oscillator),
# and no phase mode starts them together; what moves from Eco on is the
# oversampler.
ALIGN_NOTE = C4
ALIGN_FOLD = 0.001
# Two equal oscillators d samples apart are a comb: at 20 kHz their sum
# loses 20 log10 |cos(pi 20000 d / 48000)|, 0.02 dB at d = 0.05, 2 dB at half
# a sample. The phases of some sixty partials read d to a thousandth of a sample.
DELAY_NINE, DELAY_TEN = (0.05, 0.1), (0.01, 0.03)
# The mixer gives both the same level; 0.05 dB is 0.6 %.
MIXER_NINE, MIXER_TEN = (0.05, 0.1), (0.01, 0.03)


def _align_take(tier: str) -> str:
    return f"qt_align_{tier}"


def play_align(rig: Rig) -> None:
    rig.set(OSC1_PAN, -1.0)
    rig.set(OSC2_ENGINE, WAVE_SAW)
    rig.set(OSC2_LEVEL, 1.0)
    # Not 0: at 0 the engine moves oscillator 2 to +0.70 when another oscillator sounds.
    rig.set(OSC2_PAN, 1.0)
    rig.set(WARP_MODE, WARP_FOLD)
    rig.set(WARP_AMOUNT, ALIGN_FOLD)
    for tier in TIERS:
        _at_tier(rig, tier)
        hold(rig, _align_take(tier), TONE_S, ALIGN_NOTE)


def judge_align(takes: Takes) -> list[Reading]:
    where = (f"{ENGINE} (os_latency_of, align_oscillators: the mix delayed by the latency of the note) and "
             f"{OVERSAMPLING} (LATENCY_2X 23, LATENCY_4X 34)")
    try:
        sides = {}
        for tier in TIERS:
            left, right, sr = takes.stereo(_align_take(tier))
            at = _onset(0.5 * (left + right), sr)
            sides[tier] = (piece(left, sr, TONE_S, at), piece(right, sr, TONE_S, at))
        found = fundamental_hz(sides["eco"][1], sr, _note_hz(ALIGN_NOTE))
        if found["hz"] <= 0.0:
            raise ValueError(f"no note near {_note_hz(ALIGN_NOTE):.1f} Hz on the right at Eco")
        f0 = found["hz"]
        changes = {tier: left_right_change(sides["eco"], sides[tier], sr, f0) for tier in ("high", "ultra")}
    except ValueError as error:
        return [_unmeasured("oscillator 1 beside oscillator 2", error, where)]
    readings = []
    if takes.path != UR22:
        # Over the UR22 the two channels have gains of their own.
        readings.append(near(
            "Eco: oscillator 1 against oscillator 2 at the same level, the fundamental",
            changes["high"]["reference_level_db"], 0.0, nine=takes.limit(*MIXER_NINE), ten=takes.limit(*MIXER_TEN),
            unit="dB", where=f"{ENGINE} (mixer_gain; the equal-power pan of each oscillator)"))
    for tier, change in changes.items():
        d = change["delay_samples"]
        comb = 20.0 * math.log10(max(abs(math.cos(math.pi * 20000.0 * d / sr)), 1e-12))
        readings.append(near(
            f"{tier}: how much later oscillator 1 comes than oscillator 2, against Eco (on {change['partials']} partials)",
            -d, 0.0, nine=takes.limit(*DELAY_NINE), ten=takes.limit(*DELAY_TEN), unit="samples", where=where,
            hint=f"at that offset the sum of two equal oscillators loses {abs(comb):.2f} dB at 20 kHz"))
        readings.append(near(
            f"{tier}: oscillator 1 against oscillator 2, partial {change['at_partial']}, the level that moved most "
            "up to 10 kHz", -change["level_db"], 0.0, nine=takes.limit(*SAME_NINE), ten=takes.limit(*SAME_TEN),
            unit="dB", where=f"{OVERSAMPLING} (the pass band of the half-band filters)"))
    return readings


# ── 4: the tier switched while a note is held ───────────────────────────

# A note keeps the tier it started with (quality.zig); the distortion
# effect takes a new one at once, and a new rate is another delay for it:
# its path goes out and comes back (distortion.zig, control). A note struck
# at High is held while the tier goes Eco, Ultra, Eco, High; a note through
# the tube struck at Eco while it goes High, Ultra, Eco, High (the tube runs
# at twice the rate at Eco, four times at High and Ultra: three changes of rate).
UNDER_NOTE = A4
UNDER_S = 2.0
UNDER_AT_S = (0.5, 0.9, 1.3, 1.7)  # the switches, seconds after the strike
UNDER_SEQUENCES = {"note": ("high", "eco", "ultra", "eco", "high"),
                   "distortion": ("eco", "high", "ultra", "eco", "high")}
# The sharpest bend of the wave around a switch, against the held note's:
# 15 % is what the measure itself varies by (transient.step_score).
BEND_NINE, BEND_TEN = 1.5, 1.15
# Over twenty periods the level of a steady note varies by a thousandth of
# a decibel; nothing in it is to change, and 0.1 dB is the smallest change
# of a held tone that is heard.
LEVEL_NINE, LEVEL_TEN = (0.1, 0.15), (0.02, 0.05)


def _under_take(kind: str) -> str:
    return f"qt_under_{kind}"


def play_under(rig: Rig) -> None:
    for kind, sequence in UNDER_SEQUENCES.items():
        if kind == "note":
            rig.set(OSC1_ENGINE, WAVE_SINE)
            rig.set(WARP_MODE, WARP_FOLD)
            rig.set(WARP_AMOUNT, 0.3)
        else:
            rig.set(WARP_AMOUNT, 0.0)
            rig.set(DIST_MODE, DIST_TUBE)  # twice the rate at Eco, four times at High and Ultra
            rig.set(DIST_DRIVE, 0.5)
            rig.set(DIST_TONE, 1.0)
            rig.set(DIST_MIX, 1.0)
        _at_tier(rig, sequence[0])

        def switch(started: float, sequence=sequence) -> None:
            for at_s, tier in zip(UNDER_AT_S, sequence[1:]):
                rig.at(started, LEAD_S + at_s)
                rig.set(TIER, TIERS[tier][0])

        hold(rig, _under_take(kind), UNDER_S, UNDER_NOTE, during=switch)


def _level_over_periods(x: np.ndarray, period: float, periods: int = 20) -> np.ndarray:
    """The RMS of the note over `periods` periods, a period at a time."""
    size = int(round(periods * period))
    hop = max(1, int(round(period)))
    power = np.cumsum(np.concatenate([[0.0], x * x]))
    starts = np.arange(0, len(x) - size, hop)
    return np.sqrt((power[starts + size] - power[starts]) / size)


def judge_under(takes: Takes) -> list[Reading]:
    readings = []
    for kind in UNDER_SEQUENCES:
        where = (f"{ENGINE} (os_latency: the latency of a note is kept until it ends)" if kind == "note" else
                 "src/dsp/effects/distortion.zig (control, hand_over: another rate comes in over the one before, "
                 "both as late as each other; Stage.held_back)")
        try:
            mono, sr = takes.mono(_under_take(kind))
            onset = _onset(mono, sr)
            start = onset + int(0.1 * sr)
            end = onset + int((SETTLE_S + UNDER_S) * sr)
            if end > len(mono):
                raise ValueError("the take is shorter than the note")
            held = mono[start:end]
            first = UNDER_AT_S[0] - 0.1  # the first switch, in `held`
            moments = [at_s - 0.1 for at_s in UNDER_AT_S]
            bends = turned_without_step(held, sr, moments, steady_s=(0.05, first - 0.05), window_s=0.3, lead_s=0.05)
            period = sr / _note_hz(UNDER_NOTE)
            level = _level_over_periods(held, period)
            steady = float(np.median(level[: max(1, int((first - 0.1) * sr / period))]))
            change = float(np.max(np.abs(20.0 * np.log10(np.maximum(level, 1e-12) / steady))))
        except ValueError as error:
            readings.append(_unmeasured(f"{kind}: the tier switched under it", error, where))
            continue
        label = "the held note (sine, fold 0.3)" if kind == "note" else "the held note through the distortion (tube)"
        readings.append(at_most(f"{label}: the sharpest bend around the four switches, against the held note's",
                                bends["worst"], nine=BEND_NINE, ten=BEND_TEN, unit="x", where=where))
        readings.append(at_most(f"{label}: the largest change of its level over twenty periods", change,
                                nine=takes.limit(*LEVEL_NINE), ten=takes.limit(*LEVEL_TEN), unit="dB", where=where,
                                hint="a tier may change under a held note (by hand, or by itself under load) and is "
                                     "not to be heard doing it: for the oscillators it is for the notes after "
                                     "it, in the distortion the new rate is faded in over the old one"))
    return readings


# ── 5: a warp switched on and off under a held note (#545) ──────────────

# A6 (1760 Hz): a window of one period is 0.57 ms, shorter than the stretch
# the oversampler of High and Ultra left out when a warp came on (23 to 34.5
# samples, oscillator 1 missing). A band-limited passage from the dry to the
# folded wave only dips a little.
SWITCH_NOTE = A6
SWITCH_HZ = _note_hz(SWITCH_NOTE)
SWITCH_S = 1.2
# (seconds into the take, amount of the fold)
SWITCH_PLAN = ((0.30, 0.3), (0.50, 0.0), (0.70, 0.3), (0.90, 0.0))
# A sine of 1760 Hz is under a tenth of its peak for a sample or two at each
# zero crossing, the band-limited passage to the folded wave for up to ten
# (test_quality_tiers_switch); the gap was 23 (High) and 34 (Ultra).
QUIET_NINE, QUIET_TEN = 10.0, 6.0


def _switch_take(tier: str) -> str:
    return f"qt_switch_{tier}"


def longest_quiet(x: np.ndarray, below: float = 0.1) -> int:
    """The longest run of samples under `below` of the peak of `x`. A sine of
    1760 Hz is that quiet for a sample or two at each zero crossing; the gap
    the oversampler left was 16 to 34 samples."""
    x = np.abs(np.asarray(x, dtype=np.float64))
    if x.size == 0:
        return 0
    peak = float(np.percentile(x, 99.5))
    quiet = x < below * peak
    longest = run = 0
    for q in quiet:
        run = run + 1 if q else 0
        longest = max(longest, run)
    return longest


def play_switch(rig: Rig) -> None:
    rig.set(OSC1_ENGINE, WAVE_SINE)
    rig.set(WARP_MODE, WARP_FOLD)
    for tier in TIERS:
        rig.set(WARP_AMOUNT, 0.0)
        _at_tier(rig, tier)
        rig.note_on(SWITCH_NOTE, VELOCITY)
        rig.settle(0.3)

        def turn(started: float) -> None:
            for at_s, amount in SWITCH_PLAN:
                rig.at(started, at_s)
                rig.set(WARP_AMOUNT, amount)

        try:
            rig.record(_switch_take(tier), SWITCH_S, during=turn, from_onset=False)
        finally:
            rig.note_off(SWITCH_NOTE)
        rig.settle(0.2)


def judge_switch(takes: Takes) -> list[Reading]:
    readings = []
    where = f"{ENGINE} (align_oscillators: the oversampler takes up the recent past when the warp comes on, #545)"
    for tier in TIERS:
        mono, sr = takes.mono(_switch_take(tier))
        run = longest_quiet(mono[int(0.1 * sr): int((SWITCH_S - 0.1) * sr)])
        readings.append(at_most(f"{tier}: the longest stretch under a tenth of the peak while a fold comes and goes",
                                run, nine=QUIET_NINE, ten=QUIET_TEN, unit="samples", where=where,
                                hint="oscillator 1 missing for the length of the oversampler's filters "
                                     "(23 samples at High, 34 at Ultra) was the gap of #545"))
    return readings


CHECKS = [
    Check("1-AliasPerTier", "quality", play_alias, judge_alias, tuple(_alias_take(tier) for tier in TIERS),
          about="a saw at C7 folded hard: what folds back at Eco, High and Ultra against each tier's promise"),
    Check("2-SameSound", "quality", play_same, judge_same, tuple(_same_take(tier) for tier in TIERS),
          about="the partials to 10 kHz and the loudness of a folded saw at High and Ultra are those of Eco"),
    Check("3-Osc1WithOsc2", "quality", play_align, judge_align, tuple(_align_take(tier) for tier in TIERS),
          about="oscillator 1 through the oversampler stays where oscillator 2 is, in time and level"),
    Check("4-TierUnderNote", "quality", play_under, judge_under, tuple(_under_take(kind) for kind in UNDER_SEQUENCES),
          about="the tier switched four times under a held note: no step, no change of level"),
    Check("5-WarpSwitch", "quality", play_switch, judge_switch, tuple(_switch_take(tier) for tier in TIERS),
          about="a fold switched on and off under a held note leaves no gap, at Eco, High and Ultra (#545)"),
]


def get_result_recording_map() -> dict[str, list[str]]:
    return recording_map(CHECKS)


def run_quality_tiers_suite(adapter: TransportAdapter, calibration: dict, test_filter: set[str] | None = None) -> list[dict]:
    """Run the checks of the quality tiers (all, or those named in `test_filter`)."""
    return run_checks(adapter, calibration, CHECKS, test_filter=test_filter, prepare=prepare)
