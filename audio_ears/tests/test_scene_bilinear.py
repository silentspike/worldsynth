"""SCN2 checks the morph's parameters against the corners weighted bilinearly (#538, A12)."""
import numpy as np

from audio_ears.core import ws
from audio_ears.suites import scene_morph
from audio_ears.suites.scene_morph import KIND_CHANGES_AT, NOTE_HZ, SCN2_MIDDLE, bilinear_expected, middle_patch, scenes_heard


def test_the_corners_weighted_as_the_engine_weights_them():
    detune = [-24.0, 24.0, -12.0, 12.0]  # A, B, C, D of SCN2
    warp = [0.0, 0.0, 0.85, 0.85]
    assert bilinear_expected(detune, 0.25, 0.75) == -7.5
    assert abs(bilinear_expected(warp, 0.25, 0.75) - 0.6375) < 1e-12
    for x, y, corner in ((0, 0, 0), (1, 0, 1), (0, 1, 2), (1, 1, 3)):
        assert bilinear_expected(detune, x, y) == detune[corner]


def test_a_morph_that_ignores_y_is_told_apart():
    # A and B mixed by x alone: off by 9 semitones at (0.25, 0.75).
    detune = [-24.0, 24.0, -12.0, 12.0]
    x_only = (1 - 0.25) * detune[0] + 0.25 * detune[1]
    assert abs(x_only - bilinear_expected(detune, 0.25, 0.75)) > 1.0


# ── What is heard of the scenes ──────────────────────────────────

PATCHES = [{11: -24.0, 140: 0, 141: 0.0}, {11: 24.0, 140: 0, 141: 0.0}, {11: -12.0, 140: 1, 141: 0.85}, {11: 12.0, 140: 1, 141: 0.85}]


def sound(cents: float, warp: float) -> np.ndarray:
    """A sine folded back on itself the further the more warp there is."""
    phase = 2 * np.pi * NOTE_HZ * 2.0 ** (cents / 1200.0) * np.arange(48000) / 48000
    return 0.1 * np.sin((1.0 + 2.0 * warp) * np.pi / 2 * np.sin(phase)) if warp > 0.0 else 0.1 * np.sin(phase)


def scenes(morph, kind: int = 1) -> dict:
    """What is heard where the engine plays the detune and the warp `morph` gives at each place, the middle with a warp of `kind`."""
    detune, warp = [p[11] for p in PATCHES], [p[141] for p in PATCHES]
    played = [sound(*morph(detune, warp, x, y)) for x, y in ((0, 0), (1, 0), (0, 1), (1, 1))]
    cents, amount = morph(detune, warp, *SCN2_MIDDLE)
    middle = sound(cents, amount if kind else 0.0)
    direct = sound(bilinear_expected(detune, *SCN2_MIDDLE), bilinear_expected(warp, *SCN2_MIDDLE) if kind else 0.0)
    return scenes_heard(played, middle, direct, 48000, PATCHES, kind)


def test_four_scenes_and_their_middle_are_heard():
    found = scenes(lambda d, w, x, y: (bilinear_expected(d, x, y), bilinear_expected(w, x, y)))
    assert found["corners_distinct"] and found["center_is_mix"], found


def test_a_morph_that_leaves_something_out_is_heard():
    no_detune = scenes(lambda d, w, x, y: (0.0, bilinear_expected(w, x, y)))
    no_warp = scenes(lambda d, w, x, y: (bilinear_expected(d, x, y), 0.0))
    no_y = scenes(lambda d, w, x, y: (bilinear_expected(d, x, 0), bilinear_expected(w, x, 0)))
    for found in (no_detune, no_warp, no_y):
        assert not found["corners_distinct"], found
    # The corners right and the middle left on one of them.
    for corner in range(4):
        stuck = scenes(lambda d, w, x, y: (d[corner], w[corner]) if (x, y) == SCN2_MIDDLE else (bilinear_expected(d, x, y), bilinear_expected(w, x, y)))
        assert stuck["corners_distinct"] and not stuck["center_is_mix"], stuck


def test_a_middle_mixed_by_one_axis_alone_or_by_the_two_exchanged_is_heard():
    """The corners right each time: they say nothing about how the engine mixes between them."""
    wrong = {"by x alone": lambda x, y: (x, 0.0), "by y alone": lambda x, y: (0.0, y), "x and y exchanged": lambda x, y: (y, x)}
    for how, place in wrong.items():
        def morph(d, w, x, y):
            x, y = place(x, y) if (x, y) == SCN2_MIDDLE else (x, y)
            return bilinear_expected(d, x, y), bilinear_expected(w, x, y)
        found = scenes(morph)
        assert found["corners_distinct"] and not found["center_is_mix"], (how, found)


def test_a_middle_beside_the_right_one_is_heard():
    # The warp a tenth too deep: other than every corner, and not the sound of the middle.
    found = scenes(lambda d, w, x, y: (bilinear_expected(d, x, y), bilinear_expected(w, x, y) + (0.04 if (x, y) == SCN2_MIDDLE else 0.0)))
    assert found["corners_distinct"] and not found["center_is_mix"] and found["center_off_db"] > 0.5, found


def test_a_middle_that_fell_back_to_the_defaults_is_heard():
    # The pitch reset to 0 cents, and the warp off: both are the sound the engine says it plays there.
    reset = scenes(lambda d, w, x, y: (0.0 if (x, y) == SCN2_MIDDLE else bilinear_expected(d, x, y), bilinear_expected(w, x, y)))
    assert reset["corners_distinct"] and not reset["center_is_mix"] and reset["center_off_db"] < 0.5, reset
    off = scenes(lambda d, w, x, y: (bilinear_expected(d, x, y), bilinear_expected(w, x, y)), kind=0)
    assert off["corners_distinct"] and not off["center_is_mix"] and off["center_off_db"] < 0.5, off


def test_the_middle_is_where_the_engine_takes_the_kind_of_the_heaviest_corner():
    # Under this weight a kind stays with the corner played before, and a sound engine would fail.
    x, y = SCN2_MIDDLE
    assert max((1 - x) * (1 - y), x * (1 - y), (1 - x) * y, x * y) > KIND_CHANGES_AT + 0.04


def test_the_sound_the_middle_is_held_against_comes_from_the_scenes():
    patch = middle_patch(PATCHES, 1)
    assert patch.keys() == {11, 140, 141} and patch[140] == 1
    assert abs(patch[11] - 9.0) < 1e-9 and abs(patch[141] - 0.75 * 0.85) < 1e-9


def test_the_parameters_are_asked_at_the_corners_too(monkeypatch):
    class Engine:
        """As through the window: a value waits until flush_ui sends it, and no note does so here."""
        at = asked = (0.0, 0.0)

        def ws_send(self, text):
            said = scene_morph.json.loads(text)
            x, y = self.asked
            self.asked = (said["val"], y) if said["id"] == scene_morph.PARAM_MORPH_X else (x, said["val"])

        def flush_ui(self):
            self.at = self.asked

    def holds(corner_d):
        engine, scenes = Engine(), [*PATCHES[:3], corner_d]
        monkeypatch.setattr(scene_morph.time, "sleep", lambda s: None)
        monkeypatch.setattr(ws, "engine_param_values", lambda ids: {i: bilinear_expected([p[i] for p in scenes], *engine.at) for i in ids})
        return scene_morph._bilinear_checks(engine, PATCHES)

    assert holds(PATCHES[3])["ok"]
    wrong = holds({**PATCHES[3], 141: 0.5})
    assert not wrong["ok"] and any(not p["ok"] and (p["x"], p["y"]) == (1.0, 1.0) for p in wrong["points"]), wrong


def test_silence_is_no_scene():
    silent = np.zeros(48000)
    found = scenes_heard([silent] * 4, silent, silent, 48000, PATCHES, 1)
    assert not found["corners_distinct"] and not found["center_is_mix"]
