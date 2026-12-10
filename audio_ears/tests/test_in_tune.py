"""in_tune.py on sounds made here: a sound that follows the key passes, one transposed twice, beside its key, with a
foreign tone in it or silent does not. The limits are those of the suite's test of it."""
import json
from pathlib import Path

import numpy as np
import pytest

from audio_ears.analyzers.objective.in_tune import octaves_down, on_key, on_keys

SR = 48000
KEYS = [38, 62, 69, 81, 86]  # D2 D4 A4 A5 D6
NEW_OFF_NINE = 0.10
CENTS_NINE = 5.0


def hz(key):
    return 440.0 * 2 ** ((key - 69) / 12)


def saw(f, seconds=1.2, partials=20, cents=0.0):
    t = np.arange(int(SR * seconds)) / SR
    f = f * 2 ** (cents / 1200)
    return sum(np.sin(2 * np.pi * n * f * t) / n for n in range(1, partials + 1) if n * f < SR / 2)


def new_off(sound, key, home=None):
    """What lies beside the partials of the key and did not at C4."""
    home = saw(hz(60)) if home is None else home
    down = octaves_down(home, SR, hz(60))
    return on_key(home, SR, hz(60), down)["share"] - on_key(sound, SR, hz(key), down)["share"]


@pytest.mark.parametrize("key", KEYS)
def test_a_sound_that_follows_the_key_is_on_it(key):
    assert new_off(saw(hz(key)), key) < 0.001
    assert abs(on_key(saw(hz(key)), SR, hz(key))["cents_off"]) < 0.1


@pytest.mark.parametrize("key", KEYS)
def test_a_sound_transposed_twice_is_beside_it(key):
    assert new_off(saw(hz(60 + 2 * (key - 60))), key) > 0.5


def test_octaves_alone_do_not_show_it():
    """Why the suite does not play C5 and C6: transposed twice they are partials of the right key."""
    assert new_off(saw(hz(84)), 72) < 0.001


@pytest.mark.parametrize("off, passes", [(4.0, True), (6.0, False), (-4.0, True), (-6.0, False)])
def test_five_cents_part_right_from_wrong(off, passes):
    got = on_key(saw(hz(62), cents=off), SR, hz(62))["cents_off"]
    assert abs(got - off) < 0.2
    assert (abs(got) <= CENTS_NINE) is passes


def test_a_foreign_tone_six_db_down_is_too_much():
    sound = saw(hz(62))
    t = np.arange(len(sound)) / SR
    tone = np.sin(2 * np.pi * hz(62) * 2 ** (6 / 12) * t)
    tone *= 10 ** (-6 / 20) * np.sqrt(np.mean(sound ** 2) / np.mean(tone ** 2))
    assert new_off(sound + tone, 62) > NEW_OFF_NINE
    assert new_off(sound + tone * 10 ** (-10 / 20), 62) < NEW_OFF_NINE


@pytest.mark.parametrize("down", [1, 2])
def test_a_sound_an_octave_or_two_down_is_on_its_key(down):
    home = saw(hz(60 - 12 * down)) + 0.5 * saw(hz(60))
    assert octaves_down(home, SR, hz(60)) == down
    assert new_off(saw(hz(62 - 12 * down)) + 0.5 * saw(hz(62)), 62, home) < 0.001


def test_a_detuned_unison_is_on_its_key():
    def chorus(key):
        return sum(saw(hz(key), cents=c) for c in (-12, -5, 0, 5, 12))
    assert new_off(chorus(62), 62, chorus(60)) < 0.001
    assert abs(on_key(chorus(62), SR, hz(62))["cents_off"]) <= CENTS_NINE


def test_silence_is_not_in_tune():
    assert np.isnan(on_key(np.zeros(SR), SR, hz(62))["share"])


CHORD = [62, 66, 69, 73]


def bell(f, seconds=1.2, cents=0.0):
    """A carrier with the side tones of a modulator at 2.76 times its frequency, and a sine an octave below."""
    t = np.arange(int(SR * seconds)) / SR
    f = f * 2 ** (cents / 1200)
    return sum(a * np.sin(2 * np.pi * r * f * t) for r, a in ((1.0, 1.0), (1.76, 0.25), (3.76, 0.25), (6.52, 0.03), (0.5, 0.3)))


SOUNDS = [saw, bell, lambda f, cents=0.0: saw(f, partials=3, cents=cents) + 0.02 * saw(f, cents=cents)]


def asked(sound, keys=CHORD, plays=lambda key: key, level=1.0, **of_a4):
    """`on_keys` of a chord in which `keys` sound, each on the key `plays` says, against each key by itself."""
    chord = sum(sound(hz(plays(k)), **(of_a4 if k == 69 else {})) for k in keys)
    return on_keys(level * chord, SR, [hz(k) for k in CHORD], sound(hz(60)), hz(60), [sound(hz(k)) for k in CHORD])


def right(got):
    return [bool(one["asked"]) and np.isfinite(one["cents"]) and abs(one["cents"]) <= CENTS_NINE for one in got]


@pytest.mark.parametrize("sound", SOUNDS)
def test_each_key_of_a_chord_is_heard_by_itself(sound):
    got = asked(sound, cents=8.0)
    assert right(got) == [True, True, False, True], got
    assert abs(got[2]["cents"] - 8.0) < 1.0


@pytest.mark.parametrize("sound", SOUNDS)
def test_a_chord_as_a_whole_may_be_quieter_than_its_keys(sound):
    assert all(right(asked(sound, level=0.1)))


@pytest.mark.parametrize("sound", SOUNDS)
def test_a_chord_transposed_twice_is_not_there(sound):
    assert not all(right(asked(sound, plays=lambda k: 60 + 2 * (k - 60))))


@pytest.mark.parametrize("sound", SOUNDS)
@pytest.mark.parametrize("gone", CHORD)
def test_a_key_that_does_not_sound_in_the_chord_is_missed(sound, gone):
    """Also where a weak partial of another key lies on one of the missing key's."""
    got = asked(sound, [k for k in CHORD if k != gone])
    assert right(got) == [k != gone for k in CHORD], got


def test_a_key_under_another_is_not_judged():
    """The same key twice: nothing of either stands over the other, and that is no pass."""
    got = on_keys(saw(hz(69)), SR, [hz(69), hz(69)], saw(hz(60)), hz(60), [saw(hz(69))] * 2)
    assert got == [{"cents": None, "asked": 0}] * 2


# The partials of three sounds (Hz, amplitude) as their keys play by themselves, from takes of 1.5 s. Each stands for an
# error of an earlier version of `on_keys`, which looked for the first partials of the key in the chord alone.
PLAYED = json.loads((Path(__file__).parent / "data" / "chord_partials.json").read_text())


def played(sound, *keys):
    t = np.arange(int(SR * 1.5)) / SR
    return sum(a * np.sin(2 * np.pi * f * t) for key in keys for f, a in PLAYED[sound][key])


@pytest.mark.parametrize("sound", PLAYED)
@pytest.mark.parametrize("keys, wrong", [(("62", "66", "69", "73"), None), (("62", "66", "69 high", "73"), 69), (("62", "66", "69"), 73),
                                         (("62", "67", "69", "73"), 66)], ids=["as it is", "A4 30 cents high", "no C#5", "G4 for F#4"])
def test_the_chord_of_a_played_sound(sound, keys, wrong):
    got = on_keys(played(sound, *keys), SR, [hz(k) for k in CHORD], played(sound, "60"), hz(60), [played(sound, str(k)) for k in CHORD])
    assert right(got) == [k != wrong for k in CHORD], got
