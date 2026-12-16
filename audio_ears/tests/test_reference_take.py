"""A take without its tone, at rest or moving, makes the tests red that are judged by it, in every suite that has such tests."""
import numpy as np
import pytest

from audio_ears.core import reference_take
from audio_ears.suites import chorus_flanger_phaser, eq, formant, fx_distortion, fx_mix, phaser, stereo_width

SR = 48000
SECONDS = 4.0
# The loopback's noise, both channels summed, as recorded in the gaps of an EQ run: -100.7 dBFS in the fifth of the
# band the EQ suite counts as between the harmonics, so 8 dB more in all of it.
LOOP_NOISE_DB = -92.8
LOOP_GAIN = 0.5
# What the held note of the EQ suite peaks at per unit of volume, its band at +12 dB, as recorded.
HELD_PEAK = 0.565

# suite, its held note, the takes at rest, the takes that move, the tests held against them
SUITES = [
    (chorus_flanger_phaser, chorus_flanger_phaser.RIDE_NOTE, ["cho_static"], ["cho_ride", "cho_onoff"], {"5-KnobRide", "6-OnOff"}),
    (stereo_width, stereo_width.NOTE, ["ste_static"], ["ste_ride", "ste_jump"], {"5-KnobRide", "6-Jump"}),
    (phaser, phaser.TONE_RIDE, ["pha_static"], ["pha_ride", "pha_onoff"], {"7-KnobRide", "8-OnOff"}),
    (fx_mix, fx_mix.TONE, ["mix_dist_static", "mix_dela_static", "mix_reve_static"],
     [f"mix_{key}_{move}" for key in ("dist", "dela", "reve") for move in ("ride", "onoff")], set(fx_mix.RECORDINGS)),
    (fx_distortion, fx_distortion.HELD, [f"dist_held_{name.lower()}" for name, _ in fx_distortion.SWITCHED] + ["dist_held_tape"],
     ["dist_drive_ride", "dist_tone_ride", "dist_shaper_switch"], {"Drive-Ride", "Tone-Ride", "Shaper-Switch"}),
    (formant, formant.HELD, ["fmt_held_steady", "fmt_held_far", "fmt_held_off"], ["fmt_held_vowel", "fmt_held_mix"],
     {"Vowel-Jump", "Mix-Jump"}),
    (eq, eq.BAND_NOTES[eq.HELD_BAND], ["eq_held_steady"], ["eq_held_ride", "eq_held_jump", "eq_held_freq", "eq_held_q"],
     {"Gain-Ride", "Gain-Jump", "Freq-Ride", "Q-Ride"}),
]
NAMES = [suite.__name__.rsplit(".", 1)[1] for suite, *_ in SUITES]


def hz_of(note: float) -> float:
    return 440.0 * 2.0 ** ((note - 69) / 12.0)


def sine(hz: float, peak=0.1) -> np.ndarray:
    return peak * np.sin(2.0 * np.pi * hz * np.arange(int(SR * SECONDS)) / SR)


def noise(level_db: float, seed: int = 1) -> np.ndarray:
    return 10.0 ** (level_db / 20.0) * np.random.default_rng(seed).standard_normal(int(SR * SECONDS))


def judged(case, at_rest, moving) -> dict:
    suite, _, rests, moves, tests = case
    takes = {**{name: at_rest for name in rests}, **{name: moving for name in moves}}
    found = {r["name"]: r for r in suite._judge(lambda name: (takes[name], takes[name], SR) if name in takes else None)}
    assert tests <= set(found)
    return {name: found[name] for name in tests}


BLIND = {
    "silence": lambda hz: np.zeros(int(SR * SECONDS)),
    "the noise of a loopback alone": lambda hz: noise(-97.0),
    "loud noise": lambda hz: noise(-30.0),
    "a semitone off": lambda hz: sine(hz * 2.0 ** (1.0 / 12.0)),
    "an octave down": lambda hz: sine(hz / 2.0),
    "an octave up": lambda hz: sine(hz * 2.0),
}


@pytest.mark.parametrize("what", BLIND)
@pytest.mark.parametrize("case", SUITES, ids=NAMES)
def test_a_take_without_its_tone_is_red(case, what):
    take = BLIND[what](hz_of(case[1]))
    # The moved takes as blind as the one at rest: the limit moved up with them, and the tests gave a 10.
    for name, result in judged(case, take, take).items():
        assert result["objective_score"] == 0 and not result["passed"], name
        assert "NOT JUDGED: the take at rest" in result["detail"]
    # One of the two with its tone is not enough, whichever: an exactly silent moving take has nothing beside a tone.
    tone = sine(hz_of(case[1]))
    for pair in ((take, tone), (tone, take)):
        assert not any(r["passed"] or r["objective_score"] for r in judged(case, *pair).values())


UNDER_THE_TONE = {
    "noise as loud as the tone": lambda hz: sine(hz) + noise(-23.0),
    "noise 40 dB under it": lambda hz: sine(hz) + noise(-63.0),
    "a second note 3 dB under it": lambda hz: sine(hz) + sine(0.45 * hz, peak=0.07),
    "a second note 40 dB under it": lambda hz: sine(hz) + sine(0.45 * hz, peak=0.001),
}


@pytest.mark.parametrize("what", UNDER_THE_TONE)
@pytest.mark.parametrize("case", SUITES, ids=NAMES)
def test_a_take_with_its_tone_and_more_is_no_reference(case, what):
    # The right tone was there, so the take counted, and the limit moved up with what lay under it: a 10.
    take = UNDER_THE_TONE[what](hz_of(case[1]))
    for name, result in judged(case, take, take).items():
        assert result["objective_score"] == 0 and not result["passed"], (name, result["detail"])
        assert "already lie beside the tone" in result["detail"]


@pytest.mark.parametrize("case", SUITES, ids=NAMES)
def test_a_tone_at_rest_is_a_reference_inside_and_over_the_loop(case):
    tone = sine(hz_of(case[1]))
    for take in (tone, LOOP_GAIN * tone + noise(LOOP_NOISE_DB - 6.0)):
        for name, result in judged(case, take, take).items():
            assert result["objective_score"] == 10, (name, result["detail"])


# The least that each suite calls a fault, in dB under the tone: what lies beside it there is over the suite's limit.
FAULT_DB = {"formant": max(formant.JUMP_IDEAL_DB.values()) + 8.0}


@pytest.mark.parametrize("loop", [False, True], ids=["inside", "over the loop"])
@pytest.mark.parametrize("case", SUITES, ids=NAMES)
def test_what_a_move_leaves_beside_the_tone_just_over_the_limit_fails(case, loop):
    hz = hz_of(case[1])
    name = case[0].__name__.rsplit(".", 1)[1]
    tone = sine(hz, peak=0.4)
    beside = sine(0.45 * hz, peak=0.4 * 10.0 ** (FAULT_DB.get(name, -69.0) / 20.0))
    rest, moved = tone, tone + beside
    if loop:
        rest, moved = LOOP_GAIN * rest + noise(LOOP_NOISE_DB - 6.0, 1), LOOP_GAIN * moved + noise(LOOP_NOISE_DB - 6.0, 2)
    for name, result in judged(case, rest, moved).items():
        assert not result["passed"], (name, result["detail"])


def test_what_is_wrong_with_a_take_is_said():
    assert reference_take.fault(np.zeros(SR), SR, 440.0) == "is silent (-300 dBFS)"
    assert reference_take.fault(sine(2000.0), SR, 988.0) == "holds a tone at 2000 Hz, not at 988 Hz"
    assert reference_take.fault(noise(-30.0), SR, 988.0).startswith("holds no tone, only noise")
    assert reference_take.fault(np.full(SR, np.nan), SR, 988.0) == "is too short or broken"
    assert reference_take.fault(sine(988.0), SR, 988.0) is None


def ridden(volume: float, jump_db: float = 0.0, loop: bool = False) -> tuple[np.ndarray, np.ndarray]:
    """One channel of the held note at rest and under the ride of the EQ suite; `jump_db`: the gain steps by that at three quarters."""
    t = np.arange(int(SR * SECONDS)) / SR
    peak = HELD_PEAK * volume
    tone = np.sin(2.0 * np.pi * hz_of(eq.BAND_NOTES[eq.HELD_BAND]) * t)
    gain_db = eq.GAIN_DB * (2.0 * np.abs(2.0 * t / SECONDS - 1.0) - 1.0) - eq.GAIN_DB
    # Let the step fall on a crest of the sine, as hard as it can.
    at = int(0.75 * len(t)) + int(np.argmax(np.abs(tone[int(0.75 * len(t)):][:50])))
    gain_db[at:] -= jump_db
    rest, ride = peak * tone, peak * 10.0 ** (gain_db / 20.0) * tone
    if loop:
        rest, ride = LOOP_GAIN * rest + noise(LOOP_NOISE_DB - 6.0, 1), LOOP_GAIN * ride + noise(LOOP_NOISE_DB - 6.0, 2)
    return rest, ride


def gain_ride(**how) -> dict:
    rest, ride = ridden(**how)
    return judged(SUITES[-1], rest, ride)["Gain-Ride"]


def test_the_held_note_of_the_eq_is_loud_enough_for_the_loop():
    for loop in (False, True):
        result = gain_ride(volume=eq.HELD_VOLUME, loop=loop)
        print(f"  loop {loop}: {result['detail']}")
        assert result["objective_score"] == 10
    # At the volume of the other takes the noise of the loop was read as a fault of the ride.
    assert gain_ride(volume=eq.VOLUME, loop=True)["objective_score"] < 10


@pytest.mark.parametrize("loop", [False, True], ids=["inside", "over the loop"])
def test_a_control_that_jumps_under_the_ride_fails(loop):
    for jump_db in (1.0, 3.0, 6.0, 12.0):
        result = gain_ride(volume=eq.HELD_VOLUME, jump_db=jump_db, loop=loop)
        print(f"  loop {loop}, jump {jump_db} dB: {result['objective_score']} {result['detail']}")
        assert not result["passed"]
