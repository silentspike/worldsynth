"""4-Harshness is scored against the same saw without drive (#538, A14)."""
from audio_ears.suites.distortion import harshness_score


def _m(ratio, peaks):
    return {"harsh_ratio_db": ratio, "narrow_peaks_2_6k": peaks}


def test_a_drive_that_darkens_or_barely_lifts_scores_ten():
    assert harshness_score(_m(-12.6, 0), _m(-17.2, 0))[0] == 10
    assert harshness_score(_m(-12.6, 0), _m(-9.8, 0))[0] == 10


def test_lift_and_added_peaks_lower_the_score():
    assert harshness_score(_m(-12.6, 0), _m(-7.0, 1)) == (9, 5.6, 1)
    assert harshness_score(_m(-12.6, 1), _m(-4.0, 3))[0] == 7
    assert harshness_score(_m(-12.6, 0), _m(-1.0, 0))[0] == 4
    assert harshness_score(_m(-12.6, 0), _m(-12.0, 5))[0] == 4
