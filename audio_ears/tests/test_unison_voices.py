"""The reading of a unison's voices (analyzers/unison_voices.py), on unisons computed as the engine plays them."""
from functools import lru_cache

import numpy as np
import pytest

from audio_ears.analyzers import unison_voices
from audio_ears.analyzers.unison_voices import VOICE_PEAK
from audio_ears.suites.osc_analyzers import analyze_osc_recording
from audio_ears.suites.osc_test_registry import RECORDINGS
from audio_ears.suites.oscillators import _build_context

SR = 48000
CYCLE = 1 << 17  # points of the cycle a voice is read from: the steps between them lie 90 dB down
TAKES = [name for name, spec in RECORDINGS.items() if spec.group in ("O14-Unison", "O6-Supersaw")]
STACKS = [name for name in TAKES if len(_build_context(name)["voices"]) > 1]


def knob(name, what, default=None):
    """A knob of the unison the take plays, on the oscillator that plays it."""
    osc = (RECORDINGS[name].wanted or {}).get("unison_on", 1)
    return RECORDINGS[name].extra_setup.get(f"osc{osc}_uni_{what}", default)


def law(name, **changed):
    args = dict(count=knob(name, "count"), detune=knob(name, "detune"), spread=knob(name, "spread"),
                curve=knob(name, "curve", 1))
    return unison_voices.voices(**{**args, **changed})


@lru_cache(maxsize=64)
def wave(f, phase, samples, without):
    """A saw on `f` Hz from `phase` on, without the partials named: what a voice plays before its gain and place.

    Kept, for the same voices come back in take after take: softer, missing, on the other side.
    """
    partials = np.zeros(CYCLE // 2 + 1, dtype=complex)
    m = np.array([m for m in range(1, int(0.49 * SR / f) + 1) if m not in without])
    partials[m] = 0.5j * CYCLE / m
    cycle = np.fft.irfft(partials, CYCLE)
    t = np.arange(samples) / SR
    return np.interp((f * t + phase) % 1.0, np.arange(CYCLE + 1) / CYCLE, np.append(cycle, cycle[0]))


def play(name, voices, gains=None, seed=0, without=()):
    """The take `name` with these voices, each from a phase of its own; `gains` by voice, `without` these partials."""
    ctx = _build_context(name)
    rng = np.random.default_rng(seed)
    samples = int(RECORDINGS[name].dur * SR)
    out = np.zeros((samples, 2))
    for i, v in enumerate(voices):
        f = ctx["voice_hz"] * 2.0 ** (v["cents"] / 1200.0)
        gain = VOICE_PEAK * ctx["voice_gain"] * 2.0 / np.pi * (gains or {}).get(i, 1.0)
        out += wave(f, rng.uniform(), samples, frozenset(without))[:, None] * (gain * np.array([v["left"], v["right"]]))
    return out


def judged(name, x, **more):
    return analyze_osc_recording(name, x, SR, RECORDINGS[name].group, **{**_build_context(name), **more})


def test_every_take_is_long_enough_to_tell_its_voices_apart():
    for name in TAKES:
        ctx = _build_context(name)
        held = RECORDINGS[name].dur - unison_voices.SKIP_S
        assert unison_voices.needed_s(ctx["voice_hz"], SR, ctx["voices"]) < held, name


@pytest.mark.parametrize("hz, apart", [(4000.0, 0.0), (4000.0, 3.0), (18500.0, 90.0)])
def test_lines_are_read_as_they_were_put_there(hz, apart):
    # Looked for a tenth of a width beside their place; the last sample falls inside a block.
    n, rng = 2 * SR + 7, np.random.default_rng(3)
    t = np.arange(n) / SR - n / (2.0 * SR)
    freqs = hz + apart * np.arange(-2, 3) if apart else np.array([hz])
    put = rng.uniform(0.1, 1.0, (freqs.size, 2)) * np.exp(2j * np.pi * rng.uniform(size=(freqs.size, 2)) * [1, 0])
    x = np.einsum("ft,fc->tc", np.exp(2j * np.pi * freqs[:, None] * t), put).real
    found, lines = unison_voices._lines(x, SR, freqs + 0.1 * SR / n)
    assert np.abs(found - freqs).max() < 1e-6
    assert np.abs(lines - put).max() < 1e-6


@pytest.mark.parametrize("name", TAKES)
def test_the_unison_gets_the_full_score_whatever_the_phases(name):
    for seed in range(10 if name == "osc_supersaw_C2_narrow" else 2):
        result = judged(name, play(name, law(name), seed=seed))
        assert result["score"] == 10, (seed, result["detail"])


@pytest.mark.parametrize("name", STACKS)
def test_a_missing_voice_fails_whichever_it_is(name):
    count = len(law(name))
    for i in range(count) if count <= 8 else (0, 1, 7, 15):
        result = judged(name, play(name, law(name), {i: 0.0}))
        assert result["score"] == 3, (i, result["detail"])


@pytest.mark.parametrize("name", STACKS)
def test_another_detune_fails(name):
    for factor in (0.0, 0.5, 2.0):
        detune = knob(name, "detune") * factor
        assert judged(name, play(name, law(name, detune=detune)))["score"] == 3, factor


@pytest.mark.parametrize("name", [n for n in STACKS if len(law(n)) > 2])
def test_another_curve_fails(name):
    # (Two voices stand at 0 and 1: every curve leaves them there.)
    mine = knob(name, "curve", 1)
    for curve in {0, 1, 2} - {mine}:
        assert judged(name, play(name, law(name, curve=curve)))["score"] == 3, curve


@pytest.mark.parametrize("name", STACKS)
def test_the_sides_exchanged_or_another_spread_fail(name):
    voices = law(name)
    spread = knob(name, "spread")
    if spread:
        swapped = [{**v, "left": v["right"], "right": v["left"]} for v in voices]
        assert judged(name, play(name, swapped))["score"] == 3
    other = law(name, spread=0.5 * spread if spread else 0.3)
    assert judged(name, play(name, other))["score"] == 3


def test_the_spread_knob_is_shaped_before_it_places_the_voices():
    # Read from takes of the engine at 0, 0.2, 0.5 and 0.8 of the knob.
    for knob, width in ((0.0, 0.0), (0.2, 0.514), (0.5, 0.813), (0.8, 1.0)):
        assert unison_voices.width_of(knob) == pytest.approx(width, abs=0.001)


@pytest.mark.parametrize("name", ["osc_supersaw_C2_narrow", "osc_uni_16_default", "osc_uni_4_default"])
def test_a_voice_2_db_softer_fails_and_0_7_db_cost_the_full_score(name):
    assert judged(name, play(name, law(name), {2: 10 ** (-2.0 / 20)}))["score"] == 3
    assert judged(name, play(name, law(name), {2: 10 ** (-0.7 / 20)}))["score"] == 9


def test_over_a_loop_the_voices_are_held_against_each_other():
    name = "osc_uni_8_default"
    softer = 0.6 * play(name, law(name))
    assert judged(name, softer)["score"] == 3
    assert judged(name, softer, path="ur22")["score"] == 10
    assert judged(name, 0.6 * play(name, law(name), {3: 0.0}), path="ur22")["score"] == 3


def test_silence_and_one_channel_fail():
    assert judged("osc_uni_8_default", np.zeros((SR * 2, 2)))["score"] == 3
    assert judged("osc_uni_8_default", play("osc_uni_8_default", law("osc_uni_8_default"))[:, 0])["score"] == 3


@pytest.mark.parametrize("name", TAKES)
def test_a_side_turned_over_fails(name):
    # Level, pitch and side of every voice stay as they were; in mono the note is gone.
    assert judged(name, play(name, law(name)) * [1.0, -1.0])["score"] == 3


@pytest.mark.parametrize("name", TAKES)
def test_a_voice_too_many_fails(name):
    voices = law(name)
    cents = sorted(v["cents"] for v in voices)
    # Between two voices, and alone beside the only one.
    between = (cents[-1] + cents[-2]) / 2.0 if len(cents) > 1 else 15.0
    stranger = dict(min(voices, key=lambda v: np.hypot(v["left"], v["right"])), cents=between)
    assert judged(name, play(name, [*voices, stranger]))["score"] == 3


@pytest.mark.parametrize("name", TAKES)
def test_the_partials_below_the_ones_read_count_too(name):
    ctx = _build_context(name)
    first = unison_voices._partials(ctx["voice_hz"], SR, ctx["voices"])[0]
    for without in (range(1, first), [1], [2], [first // 2]):
        assert judged(name, play(name, law(name), without=without))["score"] == 3, without
