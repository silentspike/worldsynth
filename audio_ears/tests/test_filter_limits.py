"""Filter tests whose limits decided nothing: each passes on a good take, and fails on the fault it names.

The takes go through the suite's own analysis and the catalog's scoring: the
tests that passed always did so there, whatever had been measured.
"""
import numpy as np
import pytest

from audio_ears.core import capture
from audio_ears.core import path_scoring
from audio_ears.core.gates import evaluate_gate_c, evaluate_gate_d
from audio_ears.suites import filter_limits, filters_v2
from audio_ears.suites.filter_quiet import TONE_HZ
from audio_ears.suites.test_registry import FILTER_NAMES, RECORDINGS
from audio_ears.tests.test_cutoff_accuracy import _svf_lowpass

SR = 48000
RNG = np.random.default_rng(7)


@pytest.fixture(autouse=True)
def the_same_noise_in_every_order(monkeypatch):
    """Each test draws its own: what it hears does not depend on the tests before it."""
    monkeypatch.setitem(globals(), "RNG", np.random.default_rng(7))


def db(x):
    return 10 ** (x / 20)


def tone(hz, seconds, peak_db=-14.0):
    return np.sin(2 * np.pi * hz * np.arange(int(SR * seconds)) / SR) * db(peak_db)


def noise(seconds, level_db):
    return RNG.standard_normal(int(SR * seconds)) * db(level_db)


def saw(hz, seconds, peak_db=-12.0):
    t = np.arange(int(SR * seconds)) / SR
    return sum(np.sin(2 * np.pi * hz * k * t) / k for k in range(1, int(16000 / hz))) * db(peak_db) / 1.85


def judged(monkeypatch, test_id, takes, stereo=None):
    """The suite's result for one test, from the takes given."""
    silence, takes = np.zeros(100, np.float32), {**SOFT, **takes}
    monkeypatch.setattr(filters_v2, "_load", lambda name: (np.asarray(takes.get(name, silence), np.float32), SR))
    monkeypatch.setattr(filters_v2, "_load_stereo", lambda name: (
        (*(np.asarray(c, np.float32) for c in stereo[name]), SR) if stereo and name in stereo else None))
    monkeypatch.setattr(capture, "load_ur22_segment", lambda *a, **k: None)
    results = filters_v2._analyze_all([], {}, test_filter={test_id})
    result = next(r for r in results if r["name"] == test_id)
    assert "CLIP" not in str(result.get("health_issues", "")), result  # the fault put in is what fails, nothing else
    return result


def note_then(rest):
    return np.concatenate([tone(262, 1.0), np.zeros(SR), rest])


FLOORS = [f"nf_{n}" for n in FILTER_NAMES]
SOFT = {f"dr_soft_{n}": np.sin(2 * np.pi * TONE_HZ * np.arange(2 * SR) / SR) * db(-60.0) for n in FILTER_NAMES}
RANGES = [f"dr_{n}" for n in ("SVF", "Ladder", "Diode", "K35")]


def test_a_voice_that_falls_silent_has_no_noise_floor(monkeypatch):
    r = judged(monkeypatch, "22-NoiseFloor", {n: note_then(np.zeros(SR)) for n in FLOORS})
    assert r["passed"] and r["objective_score"] == 10, r


@pytest.mark.parametrize("fault", ["noise", "hum", "no note", "no recording"])
def test_the_noise_floor_fails_on(monkeypatch, fault):
    takes = {n: note_then(np.zeros(SR)) for n in FLOORS}
    # In one filter of the four: the best of them decided.
    takes["nf_K35"] = {"noise": note_then(noise(1.0, -120)), "hum": note_then(tone(50, 1.0, -60)),
                       "no note": np.zeros(3 * SR), "no recording": np.zeros(100)}[fault]
    r = judged(monkeypatch, "22-NoiseFloor", takes)
    assert not r["passed"] and r["objective_score"] < 9, r


def wandering(deviation_hz, rate_hz=2.0, hz=1000.0):
    t = np.arange(3 * SR) / SR
    return np.sin(2 * np.pi * hz * t - deviation_hz / rate_hz * np.cos(2 * np.pi * rate_hz * t)) * db(-20)


def test_a_steady_tone_has_no_jitter_wherever_its_period_ends(monkeypatch):
    # An ideal tone read 2 to 14 us, by where the recording cut it off.
    for hz in (1000.0, 997.3, 950.0):
        r = judged(monkeypatch, "23-Jitter", {"jitter_SVF": wandering(0, hz=hz), "jitter_Ladder": wandering(0)})
        assert r["passed"] and r["jitter_us"] < 0.2, r


def test_the_jitter_is_the_deviation_that_was_put_in(monkeypatch):
    r = judged(monkeypatch, "23-Jitter", {"jitter_SVF": wandering(2.0), "jitter_Ladder": wandering(0)})
    assert r["jitter_us"] == pytest.approx(2.0 / 2 ** 0.5, rel=0.1) and r["objective_score"] == 9, r


@pytest.mark.parametrize("take", [wandering(3.0), wandering(60.0, rate_hz=300.0), np.zeros(3 * SR), np.zeros(100), tone(1000, 0.3)],
                         ids=["heard", "a fast tremble", "silent", "no recording", "too short"])
def test_the_jitter_fails_on(monkeypatch, take):
    r = judged(monkeypatch, "23-Jitter", {"jitter_SVF": wandering(0), "jitter_Ladder": take})
    assert not r["passed"] and r["objective_score"] < 9, r


def test_the_jitter_of_one_channel_is_not_halved_and_a_dead_one_shows(monkeypatch):
    still, trembles = wandering(0), wandering(3.0)
    both = judged(monkeypatch, "23-Jitter", {}, {"jitter_SVF": (still, still), "jitter_Ladder": (still, still)})
    assert both["passed"] and both["objective_score"] == 10, both
    for fault in ((still, trembles), (trembles, still), (still, np.zeros(3 * SR))):
        r = judged(monkeypatch, "23-Jitter", {}, {"jitter_SVF": (still, still), "jitter_Ladder": fault})
        assert not r["passed"] and r["objective_score"] < 9, r


def test_a_clean_tone_has_the_range(monkeypatch):
    r = judged(monkeypatch, "24-DynRange", {n: tone(440, 1.5) for n in RANGES})
    assert r["passed"] and r["objective_score"] == 10, r


@pytest.mark.parametrize("right", [0.0, -1.0], ids=["in the left alone", "with the signs swapped"])
@pytest.mark.parametrize("test_id, names, take, level", [("22-NoiseFloor", FLOORS, note_then(np.zeros(SR)), -126), ("24-DynRange", RANGES, tone(440, 3.0), -126)])
def test_noise_counts_in_the_channel_that_has_more_of_it(monkeypatch, test_id, names, take, level, right):
    """The mean of both channels has half of the first and nothing of the second."""
    fault = noise(3.0, level)
    both = {n: (take + fault, take + right * fault) for n in names}
    r = judged(monkeypatch, test_id, {n: (left + r) / 2 for n, (left, r) in both.items()}, both)
    assert not r["passed"] and r["objective_score"] < 9, r


@pytest.mark.parametrize("test_id, names, take", [("22-NoiseFloor", FLOORS, note_then(np.zeros(SR))), ("24-DynRange", RANGES, tone(440, 3.0))])
def test_both_channels_sound_or_the_test_fails(monkeypatch, test_id, names, take):
    both = {n: (take, take) for n in names}
    assert judged(monkeypatch, test_id, {n: take for n in names}, both)["objective_score"] == 10
    both[names[1]] = (take, np.zeros(len(take)))
    r = judged(monkeypatch, test_id, {n: (left + r) / 2 for n, (left, r) in both.items()}, both)
    assert not r["passed"] and r["objective_score"] < 9, r


def behind_a_lowpass(x, hz=5000, order=4):
    from scipy.signal import butter, sosfilt
    return sosfilt(butter(order, hz, fs=SR, output="sos"), x)


@pytest.mark.parametrize("take", [tone(440, 1.5) + noise(1.5, -115), tone(440, 1.5) + behind_a_lowpass(noise(1.5, -110)),
                                  tone(440, 1.5) + tone(60, 1.5, -97), np.zeros(int(1.5 * SR)), noise(1.5, -20),
                                  tone(440, 1.5, -20) + tone(20, 1.5, -10), tone(466, 1.5, -14) * np.r_[np.ones(int(1.5 * SR) - 1), np.nan],
                                  tone(440, 1.5, -30) + noise(1.5, -130)],
                         ids=["noise beside it", "noise behind a lowpass", "a hum under the note", "silent", "only noise",
                              "a rumble louder than the note", "no number", "a note 100 dB above its noise"])
def test_the_range_fails_on(monkeypatch, take):
    takes = {n: tone(440, 1.5) for n in RANGES}
    takes["dr_Diode"] = take
    r = judged(monkeypatch, "24-DynRange", takes)
    assert not r["passed"] and r["objective_score"] < 9, r


@pytest.mark.parametrize("fault", [lambda soft: np.round(soft * 32768.0) / 32768.0, lambda soft: soft + noise(2.0, -110), np.zeros_like,
                                   lambda soft: 100.0 * soft], ids=["rounded to 16 bits", "noise beside it", "missing", "not soft"])
def test_the_range_beside_a_soft_tone_fails_on(monkeypatch, fault):
    takes = {n: tone(440, 1.5) for n in RANGES}
    r = judged(monkeypatch, "24-DynRange", takes)
    assert r["passed"] and r["beside_soft_tone_excess_db"] < 0, r
    r = judged(monkeypatch, "24-DynRange", {**takes, "dr_soft_Phaser": fault(SOFT["dr_soft_Phaser"])})
    assert not r["passed"] and r["objective_score"] < 9 and r["noise_beside_tone_db"] < -127, r


@pytest.mark.parametrize("fault, level", [(noise(3.0, -100), -100), (behind_a_lowpass(noise(3.0, -100)), -106.7),
                                          (tone(60, 3.0, -97), -100)], ids=["white", "behind a lowpass", "a hum"])
def test_the_noise_level_is_the_level_that_was_put_in(fault, level):
    # With harmonics of the tone beside it, and the tone between two bins: neither is noise.
    for hz in (440.0, 440.13):
        found = filter_limits.dynamic_range(tone(hz, 3.0) + tone(3 * hz, 3.0, -50) + fault, SR)
        assert found["noise_beside_tone_db"] == pytest.approx(level, abs=0.6), found


@pytest.mark.parametrize("seconds", [1.0, 1.5, 3.0])
def test_a_line_that_folds_back_beside_a_high_harmonic_is_seen(seconds):
    """The room left out grew with the harmonic, and in a second it hid what lay 15 Hz beside the 50th."""
    hz = 440.37
    clean = sum(tone(k * hz, seconds, -12 - 20 * np.log10(k)) for k in range(1, 51))
    assert filter_limits.dynamic_range(clean, SR)["noise_beside_tone_db"] == filter_limits.FLOOR_REPORTED_DB
    found = filter_limits.dynamic_range(clean + tone(50 * hz - 15.0, seconds, -70), SR)
    assert found["noise_beside_tone_db"] == pytest.approx(-73, abs=1.0), found


def test_less_than_a_second_is_not_judged():
    assert filter_limits.dynamic_range(tone(440, 0.9), SR) == {"detail": "a recording of less than a second"}


# The two oscillators of the take, notes 60 and 72: the second 7 cents above the first.
ONE = saw(261.6256, 1.5, -24) + saw(523.2511, 1.5, -24)
TWO = saw(261.6256 * 2 ** (7 / 1200), 1.5, -24) + saw(523.2511 * 2 ** (7 / 1200), 1.5, -24)


def at_pan(pan):
    """The two at this pan to each side, at equal power."""
    near, far = np.sin((1 + pan) * np.pi / 4), np.cos((1 + pan) * np.pi / 4)
    return ONE * near + TWO * far, ONE * far + TWO * near


def panned(middle=None, apart=None):
    apart = apart or at_pan(0.8)
    middle = middle or (ONE, ONE)
    return {**{f"stereo_{n}": apart for n in ("SVF", "Ladder")}, **{f"stereo_centre_{n}": middle for n in ("SVF", "Ladder")}}


def stereo_result(monkeypatch, stereo):
    return judged(monkeypatch, "19-Stereo", {n: l + r for n, (l, r) in stereo.items()}, stereo)


def test_panned_apart_is_wide_and_the_middle_is_the_same_on_both_sides(monkeypatch):
    r = stereo_result(monkeypatch, panned())
    assert r["passed"] and r["objective_score"] >= 9, r


@pytest.mark.parametrize("apart", [at_pan(0), at_pan(-0.8), at_pan(0.08), at_pan(0.7), at_pan(1.0)],
                         ids=["a pan that does nothing", "the sides swapped", "a tenth of the way", "a little less", "all the way"])
def test_the_stereo_fails_on(monkeypatch, apart):
    r = stereo_result(monkeypatch, panned(apart=apart))
    assert not r["passed"] and r["objective_score"] < 9, r


def test_one_filter_that_is_mono_fails_the_stereo(monkeypatch):
    stereo = panned()
    stereo["stereo_Ladder"] = (ONE + TWO, ONE + TWO)
    r = stereo_result(monkeypatch, stereo)
    assert not r["passed"], r


def test_the_stereo_fails_on_a_middle_that_differs_or_is_missing(monkeypatch):
    r = stereo_result(monkeypatch, panned(middle=(ONE, ONE + noise(1.5, -38))))
    assert not r["passed"] and r["stereo_centre_correlation"] < 0.99, r
    r = stereo_result(monkeypatch, panned(middle=(ONE, ONE * db(-1))))
    assert not r["passed"] and r["stereo_centre_correlation"] > 0.99, r
    stereo = panned()
    del stereo["stereo_centre_Ladder"]
    r = stereo_result(monkeypatch, stereo)
    assert not r["passed"], r


CHORD = tuple(440.0 * 2 ** ((note - 69) / 12) for note in filter_limits.CHORD_NOTES)


def chord(seconds=2.0, peak_db=-6.0, notes=CHORD, opens=lambda note, t: t, late=0.0):
    """The chord of P7 as the engine plays it, from 0.8 s after the keys: `opens(note, seconds)` is the time at which
    the envelope of that voice stands."""
    held = np.arange(int(SR * seconds)) / SR + filter_limits.CHORD_HELD_S + late
    x = np.zeros(len(held))
    for n, hz in enumerate(notes):
        charge = 1.5 * (1 - 3.0 ** -np.clip(opens(n, held) / 3.0, 0, 1))
        cutoff = np.tan(np.pi * 1500 * 2 ** (3 * charge) / SR)
        for k in range(1, int(16000 / hz)):
            w = np.tan(np.pi * k * hz / SR) / cutoff
            x += np.sin(2 * np.pi * k * hz * held + n) / k / np.sqrt((1 - w * w) ** 2 + (1.4 * w) ** 2)
    return x / np.max(np.abs(x)) * db(peak_db)


def test_the_voices_pass_rich_and_fail_when_they_wander_or_are_quiet(monkeypatch):
    good = judged(monkeypatch, "P7-VoiceChar", {"voices": chord()})
    assert good["passed"] and good["objective_score"] >= 9, good
    # From a chord to hiss and back: the limit of the variation was dropped.
    x = chord()
    x = np.where((np.arange(len(x)) // (SR // 4)) % 2, np.diff(noise(2.0, -18), append=0.0), tone(100, 2.0, -6.0) + 0.02 * x)
    wild = judged(monkeypatch, "P7-VoiceChar", {"voices": x})
    assert wild["centroid_cv"] > 0.5 and not wild["passed"], wild
    for lost in [CHORD[:k] + CHORD[k + 1:] for k in range(7)] + [CHORD[:1]]:
        r = judged(monkeypatch, "P7-VoiceChar", {"voices": chord(notes=lost)})
        assert not r["passed"] and r["chord_notes_missing"] > 0, r
    quiet = judged(monkeypatch, "P7-VoiceChar", {"voices": chord(peak_db=-30.0)})
    assert not quiet["passed"], quiet


def test_a_chord_whose_filters_stand_still_fails_however_its_notes_beat(monkeypatch):
    late = judged(monkeypatch, "P7-VoiceChar", {"voices": chord(late=0.05)})
    assert late["passed"] and late["objective_score"] >= 9, late
    still = judged(monkeypatch, "P7-VoiceChar", {"voices": chord(opens=lambda note, t: 1.0 + 0 * t)})
    # The beats alone are over the limit that stood here (0.005).
    assert still["centroid_cv"] > 0.02 and still["chord_notes_missing"] == 0, still
    assert still["voice_opening_off_db"] > 10 and still["objective_score"] < 9 and not still["passed"], still
    for stuck in range(7):
        one = judged(monkeypatch, "P7-VoiceChar", {"voices": chord(opens=lambda note, t: t if note != stuck else 1.0 + 0 * t)})
        assert one["voice_opening_off_db"] > 4 and one["chord_notes_missing"] == 0 and not one["passed"], (stuck, one)


def test_a_filter_that_is_not_silent_decides_gate_c(monkeypatch):
    r = judged(monkeypatch, "22-NoiseFloor", {n: np.zeros(3 * SR) for n in FLOORS})
    gate = evaluate_gate_c([r])
    assert not gate.passed and "22-NoiseFloor" in gate.blocker


def test_the_jitter_is_not_measured_on_the_loop(monkeypatch):
    still = {f"jitter_{n}": tone(1000, 3.0) for n in ("SVF", "Ladder")}
    good = judged(monkeypatch, "23-Jitter", still)
    filters_v2._add_ur22_same_analysis([good], [], {}, {"23-Jitter"})
    monkeypatch.setattr(path_scoring, "score_ur22_recording", lambda name, *a: {"name": name, "score": 10})
    path_scoring.attach_ur22_scores([good], {"23-Jitter": list(still)}, {})
    assert good["ur22_score"] is None and good["ur22_passed"] is None and good["passed"], good
    assert good["ur22_detail"].startswith("NOT MEASURED") and "Jitter=" in good["ur22_detail"], good
    loop = evaluate_gate_d({"ur22_noise_floor_db": -80.0}, [], [
        good, {"name": "2-Slope", "gate": "hard", "ur22_score": 10, "passed": True}])
    assert [t["judges"] for t in loop.tests if "judges" in t] == ["2-Slope"]


def over_the_loop(monkeypatch, test_id, of_the_filter=None, unsteady=None):
    """The test's result with the copies of a loop that rests at -93 dBFS: `of_the_filter` stands in the left of the
    comb's copy as well, and the rest `unsteady` is 1 dB louder than the others."""
    takes = {**{n: note_then(np.zeros(SR)) for n in FLOORS}, **{n: tone(440, 3.0) for n in RANGES}, **SOFT}
    good = judged(monkeypatch, test_id, takes)
    assert good["passed"], good

    def copy(name):
        sent = np.asarray(takes.get(name, np.zeros(2 * SR)))
        sides = [sent + noise(len(sent) / SR, -93.0 + (name == unsteady)) for _ in range(2)]
        if of_the_filter is not None and name in ("nf_Comb", "dr_soft_Comb"):
            sides[0] = sides[0] + noise(len(sent) / SR, of_the_filter)
        return (*(side.astype(np.float32) for side in sides), SR)

    monkeypatch.setattr(filters_v2, "_load_stereo", copy)
    filters_v2._add_ur22_same_analysis([good], [], {"not": "None"}, {test_id})
    # The likeness of the copies has no say in it.
    monkeypatch.setattr(path_scoring, "score_ur22_recording", lambda name, *a: {"name": name, "score": 10})
    path_scoring.attach_ur22_scores([good], {test_id: list(takes)}, {})
    gate = evaluate_gate_d({"ur22_noise_floor_db": -80.0}, [], [good])
    assert [t["judges"] for t in gate.tests if "judges" in t] == [test_id]
    return good, gate


@pytest.mark.parametrize("test_id", ["22-NoiseFloor", "24-DynRange"])
def test_over_the_loop_a_filter_is_held_against_the_loop_at_rest(monkeypatch, test_id):
    r, gate = over_the_loop(monkeypatch, test_id)
    assert r["ur22_score"] == 10 and r["ur22_passed"] and "loop at rest" in r["ur22_detail"], r
    # Its own noise 7 dB under the loop's is 0.8 dB more, 5 dB under it 1.2 dB: in one channel, which half of the mean has.
    r, _ = over_the_loop(monkeypatch, test_id, of_the_filter=-100.0)
    assert r["ur22_score"] == 10 and r["ur22_passed"], r
    r, gate = over_the_loop(monkeypatch, test_id, of_the_filter=-98.0)
    assert r["ur22_score"] == 3 and not r["ur22_passed"] and "left: " in r["ur22_detail"] and "Comb" in r["ur22_detail"], r
    assert not gate.passed


@pytest.mark.parametrize("test_id, rest", [("22-NoiseFloor", "nf_rest_3"), ("24-DynRange", "dr_rest_3")])
def test_a_loop_that_does_not_stand_still_gives_no_verdict_and_no_pass(monkeypatch, test_id, rest):
    r, gate = over_the_loop(monkeypatch, test_id, unsteady=rest)
    assert r["ur22_score"] == 0 and not r["ur22_passed"] and "NOT CHECKED" in r["ur22_detail"] and not gate.passed, r


def keytracked(tracking, seed=0, other_noise=()):
    """The recordings of 8-KeyTrack as the suite's own table asks for them, through the engine's low-pass, the cutoff
    following the note by `tracking` of what is asked. A note has its own noise, the same in every take of it, as in
    the engine; the takes begin at different places in it. At the notes of `other_noise` the reference has another."""
    takes = {}
    for name, spec in RECORDINGS.items():
        if spec.group == "8-KeyTrack":
            s = spec.setup
            reference = name.startswith("kt_ref_")
            rng = np.random.default_rng([seed, spec.note, int(reference and spec.note in other_noise)])
            late = 0 if reference else 92 + spec.note
            source = rng.standard_normal(2 * SR + late)[late:] * db(-14) if s["osc"] == 4 else saw(
                440.0 * 2 ** ((spec.note - 69) / 12), 2.0)
            cutoff = s["cutoff"] * 2 ** (tracking * s["keytrack"] * (spec.note - 60) / 12)
            takes[name] = _svf_lowpass(source, cutoff, k=2.0 * (1.0 - s["reso"]))
    return takes


def test_a_cutoff_that_follows_the_note_passes(monkeypatch):
    r = judged(monkeypatch, "8-KeyTrack", keytracked(1.0))
    assert r["passed"] and r["objective_score"] >= 9, r


@pytest.mark.parametrize("other_noise", [(36,), (84,), (36, 60, 84)], ids=str)
def test_another_noise_than_the_references_is_no_measurement(monkeypatch, other_noise):
    """The fit of two noises is chance: one sound filter in three was over the limit at 500 Hz, and none said so."""
    r = judged(monkeypatch, "8-KeyTrack", keytracked(1.0, other_noise=other_noise))
    assert not r["passed"] and r["objective_score"] < 9 and "keytrack_worst_error_pct" not in r, r
    assert r["objective_score"] == 0 and r["passed"] is False, r
    assert r["detail"].startswith("NOT MEASURED") and all(f"{midi} (coherence 0." in r["detail"] for midi in other_noise), r


@pytest.mark.parametrize("tracking", [0.0, 0.5, 0.95, -1.0], ids=["none", "half", "a little short", "the wrong way"])
def test_the_key_tracking_fails_on(monkeypatch, tracking):
    """On a saw the ratio of the centroids gave a filter that stayed where it was 10 points."""
    r = judged(monkeypatch, "8-KeyTrack", keytracked(tracking))
    assert not r["passed"] and r["objective_score"] < 9, r
