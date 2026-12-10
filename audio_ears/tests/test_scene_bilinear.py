"""SCN2 checks the morph's parameters against the corners weighted bilinearly (#538, A12)."""
from audio_ears.suites.scene_morph import bilinear_expected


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
