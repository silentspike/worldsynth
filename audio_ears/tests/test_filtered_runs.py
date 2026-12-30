"""A run of some tests of the filter suite looks at the recordings of those tests, and says so when there are none."""
import numpy as np
import pytest

from audio_ears.core import capture
from audio_ears.suites import filters_v2
from audio_ears.suites.filter_limits import RANGE_TONE_HZ
from audio_ears.suites.filter_quiet import RESTS, TONE_HZ, is_rest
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
    assert (r["objective_score"], r["passed"]) == (0, False) and f"no verdict, no recording of: {STABILITY[3]}" in r["detail"], r


def test_no_recording_at_all_is_no_verdict_and_red(takes):
    for name in STABILITY:
        (takes / f"{name}.f32raw").unlink()
    r = stability({"12-Stability"})
    assert (r["objective_score"], r["passed"]) == (0, False) and "no verdict" in r["detail"], r


def routed(takes):
    """The three routings of a low pass and a high pass, as they should sound."""
    t = np.arange(3 * SR) / SR
    low, mid, high = (0.1 * np.sin(2 * np.pi * hz * t) for hz in (100, 1000, 8000))
    write(takes, "dual_serial", mid + 0.01 * (low + high))
    write(takes, "dual_parallel", low + mid + high)
    np.column_stack([low + mid, mid + high]).astype(np.float32).tofile(takes / "dual_split.f32raw")


@pytest.mark.parametrize("gone", [(), ("dual_parallel",), ("dual_split",), ("dual_parallel", "dual_split")], ids=["none", "parallel", "split", "both"])
@pytest.mark.parametrize("test_filter", [{"15-DualRouting"}, None])
def test_the_chain_alone_is_no_verdict_on_the_other_routings(takes, test_filter, gone):
    routed(takes)
    for name in gone:
        (takes / f"{name}.f32raw").unlink()
    r = next(r for r in filters_v2._analyze_all([], {}, test_filter=test_filter) if r["name"] == "15-DualRouting")
    if gone:
        assert (r["objective_score"], r["passed"]) == (0, False), r["detail"]
        assert f"no verdict, no recording of: {', '.join(gone)};" in r["detail"], r["detail"]
    else:
        assert (r["objective_score"], r["passed"]) == (10, True), r["detail"]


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
    # The range is measured beside the note its test plays, and no other tone is taken for it: the full one, the one at
    # -60 dBFS, and none where the loop is at rest.
    second = 2 * np.pi * np.arange(3 * SR) / SR
    for name in AGGREGATES["24-DynRange"].recordings:
        tone = 0.001 * np.sin(TONE_HZ * second) if name.startswith("dr_soft_") else 0.2 * np.sin(RANGE_TONE_HZ * second)
        write(takes, name, np.zeros(3 * SR) if is_rest(name) else tone)
    asked, rule = {}, filters_v2.score_recording

    def score(name, metrics):
        asked[name] = rule(name, metrics)  # a measure that is not there ends the test here
        return asked[name]

    monkeypatch.setattr(filters_v2, "score_recording", lambda name, metrics: score(name, dict(metrics)))
    results = filters_v2._analyze_all([], {}, test_filter=None)
    assert not [r["name"] for r in results if "NO VERDICT" in r["detail"]]
    # And every test gives the catalog what its conditions read: without it they are not met, whatever was measured.
    assert not {r["name"]: r["missing_metrics"] for r in results if r.get("missing_metrics")}
    # These have no measure of their own: the spectrum of the voices is judged as the test, and the takes of the loop at rest
    # and of the tones at -60 dBFS are read together by theirs. None of them is given a grade.
    together = {"voices", *(name for name in RECORDINGS if is_rest(name) or name.startswith("dr_soft_"))}
    assert len(together) == 1 + 2 * RESTS + 8 and set(RECORDINGS) - set(asked) == together
    alone = {r["name"]: r for r in results if r["name"] in together}
    assert set(alone) == together and not [name for name, r in alone.items() if r.get("objective_score") is not None]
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


def triangle(cut, partials=40):
    """Two seconds of one held triangle, or of its first partials, the take begun `cut` samples later."""
    t = (np.arange(2 * SR) + cut) / SR
    return (0.2 * sum((-1) ** ((k - 1) // 2) / k**2 * np.sin(2 * np.pi * k * 261.6256 * t) for k in range(1, partials, 2))).astype(np.float32)


def test_one_sound_taken_at_three_moments_has_one_centroid_and_a_brighter_one_another(takes):
    def morph(*sounds):
        for place, sound in zip(("0.0", "0.5", "1.0"), sounds):
            write(takes, f"morph_{place}", sound)
        return next(r for r in filters_v2._analyze_all([], {}, test_filter={"7-Morph"}) if r["name"] == "7-Morph")

    spreads = [abs(morph(triangle(0), triangle(a), triangle(b))["morph_spread_hz"]) for a, b in ((23, 46), (61, 92), (92, 138))]
    assert max(spreads) < 1.0, spreads
    dark, bright = triangle(0), SOUND
    opened = morph(dark, 0.7 * dark + 0.3 * bright, bright)
    assert opened["objective_score"] == 10 and opened["passed"], opened["detail"]
    assert not morph(bright, 0.7 * dark + 0.3 * bright, dark)["passed"]
    # One that opens by less than 500 Hz moves, and is no nine.
    little = morph(dark, 0.99 * dark + 0.01 * bright, 0.98 * dark + 0.02 * bright)
    assert 200 < little["morph_spread_hz"] < 500 and little["objective_score"] < 9, little["detail"]


def test_a_comb_that_changes_the_noise_in_a_sound_too_little_is_no_nine(takes):
    noise = np.random.default_rng(1).standard_normal(SOUND.size) * 0.1

    def comb(low, high):
        for name, share in (("ks_lo", low), ("ks_hi", high)):
            write(takes, name, ((1 - share) * SOUND + share * noise).astype(np.float32))
        return next(r for r in filters_v2._analyze_all([], {}, test_filter={"14-CombChar"}) if r["name"] == "14-CombChar")

    far, near = comb(0.02, 0.9), comb(0.88, 0.9)
    assert far["objective_score"] >= 9 and far["comb_char_flatness_diff"] > 0.15, far["detail"]
    assert near["objective_score"] < 9 and near["comb_char_flatness_diff"] < 0.02, near["detail"]


@pytest.mark.parametrize("low, high", [(1, 0), (0, 1), (0, 0), (1, 1e-3), (1e-3, 1), (0.01, 0.01), (1, 0.3)],
                         ids=["high silent", "low silent", "both silent", "high 60 dB down", "low 60 dB down", "both 40 dB down", "the same sound, 10 dB down"])
def test_a_comb_that_is_silent_or_only_quieter_has_no_character(takes, low, high):
    """Silence differs from a sound in its flatness as well: a comb that gave nothing got 10 points."""
    noise = np.random.default_rng(1).standard_normal(SOUND.size) * 0.1
    dull, open_ = 0.98 * SOUND + 0.02 * noise, 0.1 * SOUND + 0.9 * noise
    same = low == 1 and high == 0.3
    write(takes, "ks_lo", (low * dull).astype(np.float32))
    write(takes, "ks_hi", (high * (dull if same else open_)).astype(np.float32))
    r = next(r for r in filters_v2._analyze_all([], {}, test_filter={"14-CombChar"}) if r["name"] == "14-CombChar")
    assert not r["passed"] and r["objective_score"] == 3, r["detail"]


@pytest.mark.parametrize("silent", [("ks_hi",), ("ks_lo",), ("ks_lo", "ks_hi")], ids=["high", "low", "both"])
def test_the_noise_of_an_analog_loop_is_no_comb(takes, silent):
    """An interface with nothing playing reads up to -67 dBFS, most of it below 20 Hz (analyzers/objective/spectrum.py)."""
    rng = np.random.default_rng(2)
    for name, share in (("ks_lo", 0.02), ("ks_hi", 0.9)):
        sound = (1 - share) * SOUND + share * 0.1 * rng.standard_normal(SOUND.size)
        drift = np.cumsum(rng.standard_normal(SOUND.size))
        drift -= np.linspace(drift[0], drift[-1], drift.size)
        loop = drift / np.sqrt(np.mean(drift ** 2)) * 10 ** (-67 / 20) + 1e-5 * rng.standard_normal(SOUND.size)
        write(takes, name, (loop if name in silent else sound).astype(np.float32))
    r = next(r for r in filters_v2._analyze_all([], {}, test_filter={"14-CombChar"}) if r["name"] == "14-CombChar")
    assert not r["passed"] and r["objective_score"] == 3, r["detail"]


def test_a_tone_that_stands_still_reads_as_still_wherever_its_take_was_cut(takes):
    """P7 reads how far the centroid strays. The frames that hung over the ends strayed by themselves. One tone, for
    the reading alone: the test asks for a chord, and seven notes that stand still beat with each other (0.03)."""
    def voices(sound):
        write(takes, "voices", sound.astype(np.float32))
        return next(r for r in filters_v2._analyze_all([], {}, test_filter={"P7-VoiceChar"}) if r["name"] == "P7-VoiceChar")

    t = np.arange(2 * SR + 400) / SR
    still = 0.3 * sum(np.sin(2 * np.pi * k * 261.6256 * t) / k for k in range(1, 40))
    for cut in (0, 61, 137, 300):
        r = voices(still[cut:][:2 * SR])
        assert r["centroid_cv"] < 1e-3 and r["chord_notes_missing"] == 6 and not r["passed"], r["detail"]
    # Its upper partials come and go twice a second: by a little, and by enough.
    dark = 0.3 * np.sin(2 * np.pi * 261.6256 * t)
    sway = np.sin(2 * np.pi * 2.0 * t)
    little, enough = (voices((dark + (1 + depth * sway) * (still - dark))[:2 * SR]) for depth in (0.01, 0.3))
    assert little["centroid_cv"] < 0.005 and enough["centroid_cv"] > 0.01, (little["detail"], enough["detail"])
