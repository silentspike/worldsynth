"""A run of some tests of the filter suite looks at the recordings of those tests, and says so when there are none."""
import numpy as np
import pytest

from audio_ears.core import capture
from audio_ears.suites import filters_v2
from audio_ears.suites.filter_limits import RANGE_TONE_HZ
from audio_ears.suites.test_registry import AGGREGATES, RECORDINGS

SR = 48000
STABILITY = AGGREGATES["12-Stability"].recordings
SOUND = (0.2 * (2 * ((220.0 * np.arange(2 * SR) / SR) % 1.0) - 1)).astype(np.float32)
BROKEN = SOUND.copy()
BROKEN[40000:] = np.nan


def write(folder, name, signal):
    np.column_stack([signal, signal]).astype(np.float32).tofile(folder / f"{name}.f32raw")


@pytest.fixture
def takes(tmp_path, monkeypatch):
    for module in (filters_v2, capture):
        monkeypatch.setattr(module, "WAV_DIR", tmp_path)
    monkeypatch.setattr(filters_v2, "_plog", lambda line: None)
    for name in RECORDINGS:
        write(tmp_path, name, SOUND)
    return tmp_path


def stability(test_filter):
    results = filters_v2._analyze_all([], {}, test_filter=test_filter)
    return next(r for r in results if r["name"] == "12-Stability")


# By the test's name, beside another test, by the names of its recordings, and the whole suite.
ASKED = [{"12-Stability"}, {"12-Stability", "6-Drive"}, set(STABILITY), None]


@pytest.mark.parametrize("test_filter", ASKED)
def test_sixteen_sound_recordings_pass_however_they_are_asked_for(takes, test_filter):
    r = stability(test_filter)
    assert (r["objective_score"], r["passed"], r["detail"]) == (10, True, "16/16")


@pytest.mark.parametrize("test_filter", ASKED)
def test_one_recording_with_nan_is_red_however_it_is_asked_for(takes, test_filter):
    write(takes, STABILITY[1], BROKEN)
    r = stability(test_filter)
    assert r["objective_score"] < 9 and r["passed"] is False and r["detail"].startswith("15/16"), r


@pytest.mark.parametrize("test_filter", [{"12-Stability"}, set(STABILITY), None])
def test_a_missing_recording_is_no_verdict_and_red(takes, test_filter):
    (takes / f"{STABILITY[3]}.f32raw").unlink()
    r = stability(test_filter)
    assert r["objective_score"] < 9 and r["passed"] is False and f"no verdict, no recording of: {STABILITY[3]}" in r["detail"], r


def test_no_recording_at_all_is_no_verdict_and_red(takes):
    for name in STABILITY:
        (takes / f"{name}.f32raw").unlink()
    r = stability({"12-Stability"})
    assert r["objective_score"] < 9 and r["passed"] is False and "no verdict" in r["detail"], r


def test_one_recording_asked_for_is_judged_alone(takes):
    write(takes, STABILITY[1], BROKEN)  # not asked for
    r = stability({STABILITY[0]})
    assert (r["passed"], r["detail"]) == (True, "1/1")


def test_a_part_of_a_name_is_judged_as_it_is_recorded(takes):
    # `--groups Stability` recorded the sixteen and gave no result at all.
    write(takes, STABILITY[1], BROKEN)
    assert stability({"Stability"})["passed"] is False


def test_no_recording_belongs_to_two_groups():
    # The analysis takes a group for asked when one of its recordings is.
    names = [name for group in AGGREGATES.values() for name in group.recordings]
    assert len(names) == len(set(names)) == len(RECORDINGS)


def test_a_run_of_one_test_judges_its_recordings_too(takes):
    # In a run of the whole suite each recording has a line of its own; in one of a test by its name they had none.
    names = {r["name"] for r in filters_v2._analyze_all([], {}, test_filter={"12-Stability"})}
    assert names == {"12-Stability", *STABILITY}


HELD = 0.2 * np.sin(2 * np.pi * 261.63 * np.arange(3 * SR) / SR)
SWEPT = HELD * (1.0 + 0.1 * np.sin(np.pi * np.arange(3 * SR) / SR))  # the level goes up and down by 1.7 dB, without a step
JUMPED = SWEPT.copy()
JUMPED[SR:SR + 400] += 0.002 * np.exp(-np.arange(400) / 40.0)  # a hundredth of the peak


@pytest.mark.parametrize("group", ["P1-Smoothness", "17-Zipper"])
@pytest.mark.parametrize("signal, low, high", [(SWEPT, 9, 10), (JUMPED, 0, 7), (HELD, 0, 0)], ids=["glides", "jumps", "stands still"])
def test_a_recording_of_a_sweep_is_judged_by_the_rule_of_its_test(takes, group, signal, low, high):
    # Each recording had a 5 whatever was in it, beside a 10 of the test made of them.
    names = AGGREGATES[group].recordings
    for name in names:
        write(takes, name, signal)
    scores = {r["name"]: (r["objective_score"], r["passed"]) for r in filters_v2._analyze_all([], {}, test_filter={group})}
    assert low <= scores[group][0] <= high and scores[group][1] is (low >= 9), scores
    # That the level has to move is asked of the cutoff alone.
    for name in names if signal is not HELD else [n for n in names if n in ("zipper", "sweep_cutoff")]:
        assert scores[name] == scores[group], scores


def test_the_range_beside_another_note_is_no_measurement(takes):
    # Every take here holds the saw at 220 Hz. Taken for the note at 440 Hz, its own lines would be the noise, or left out with it.
    r = next(r for r in filters_v2._analyze_all([], {}, test_filter={"24-DynRange"}) if r["name"] == "24-DynRange")
    assert r["objective_score"] < 9 and r["passed"] is False and "NOT MEASURED" in r["detail"], r
    assert not {"noise_beside_tone_db", "dynamic_range_db"} & set(r) and r["detail"].count("the loudest line is at 220 Hz") == 8, r  # four filters, each channel for itself


def test_every_rule_asks_for_what_its_analysis_measured(takes, monkeypatch):
    # The range is measured beside the note its test plays, and no other tone is taken for it.
    for name in AGGREGATES["24-DynRange"].recordings:
        write(takes, name, 0.2 * np.sin(2 * np.pi * RANGE_TONE_HZ * np.arange(3 * SR) / SR))
    asked, rule = {}, filters_v2.score_recording

    def score(name, metrics):
        asked[name] = rule(name, metrics)  # a measure that is not there ends the test here
        return asked[name]

    monkeypatch.setattr(filters_v2, "score_recording", lambda name, metrics: score(name, dict(metrics)))
    results = filters_v2._analyze_all([], {}, test_filter=None)
    assert not [r["name"] for r in results if "NO VERDICT" in r["detail"]]
    # And every test gives the catalog what its conditions read: without it they are not met, whatever was measured.
    assert not {r["name"]: r["missing_metrics"] for r in results if r.get("missing_metrics")}
    # One recording has no measure of its own: the spectrum of the voices is judged as the test.
    assert set(RECORDINGS) - set(asked) == {"voices"}
    scored = [name for name, given in asked.items() if isinstance(given, int)]
    assert len({RECORDINGS[name].group for name in scored}) >= 20, scored
    for name in scored:
        with pytest.raises(KeyError):
            rule(name, {})


def test_a_recording_without_its_measure_has_no_verdict_and_is_red(takes, monkeypatch):
    rule = filters_v2.score_recording
    monkeypatch.setattr(filters_v2, "score_recording", lambda name, metrics: rule(name, {"detail": "nothing"}))
    results = {r["name"]: r for r in filters_v2._analyze_all([], {}, test_filter={"17-Zipper"})}
    assert (results["zipper"]["objective_score"], results["zipper"]["passed"]) == (0, False)
    assert results["zipper"]["detail"].startswith("NO VERDICT: its rule asks for 'worst_bend'")
