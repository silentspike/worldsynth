"""The single tests of advanced_engines are judged on their copies too: by the analysis of the capture, and as strict."""
import numpy as np
import pytest

import audio_ears.core.capture as capture
from audio_ears.core import genome_model
from audio_ears.suites import advanced_engines as suite
from audio_ears.suites.advanced_test_registry import AGGREGATES, RECORDINGS, SPECTRAL_PARTIALS_HZ, expand_test_filter
from audio_ears.suites.advanced_analyzers import difference_score_db, spectral_corr

SR = 48000
# The gain and the noise of a loop, as calibrated in a run of this suite.
CALIBRATION = {"gain_offset_db": -5.92, "ur22_noise_floor_db": -99.5}
SINGLE = [name for name, spec in RECORDINGS.items() if spec.role != "baseline" and not AGGREGATES[spec.group].informational]


def copy_of(x: np.ndarray, seed: int = 3, gain_db: float = -5.92) -> np.ndarray:
    """What the loop makes of a take: later by a quarter of a sample, nothing from 22 kHz on, lower, with its noise."""
    n = 2 * len(x)
    f = np.fft.rfftfreq(n, 1.0 / SR)
    response = 10.0 ** (gain_db / 20.0) * np.clip((22000.0 - f) / 2000.0, 0.0, 1.0) * np.exp(-0.5j * np.pi * f / SR)
    noise = 10.0 ** (-99.5 / 20.0) * np.random.default_rng(seed).standard_normal(len(x))
    return np.fft.irfft(np.fft.rfft(x, n) * response, n)[:len(x)] + noise


def saw(hz: float, seconds: float = 1.8, level: float = 0.03, phase: float = 0.0) -> np.ndarray:
    t = np.arange(int(seconds * SR)) / SR
    return level * sum(np.sin(2 * np.pi * k * hz * t + phase * k) / k for k in range(1, int(20000 / hz) + 1))


def phase_distortion(hz: float, *bends: float, seconds: float = 1.5, level: float = 0.04) -> np.ndarray:
    """The oscillator of the engine: a sine read through a phase of two straight pieces, behind the warps `bends` (powers of the phase)."""
    phase = (hz * np.arange(int(seconds * SR)) / SR) % 1.0
    for amount in bends:
        phase = phase ** (1.0 + 3.0 * amount)
    knee = 0.5 - 0.65 * 0.45
    return level * np.sin(2 * np.pi * (np.where(phase < knee, 0.5 * phase / knee, 0.5 + 0.5 * (phase - knee) / (1.0 - knee)) + 0.25))


def judged(name: str, takes: dict[str, np.ndarray], monkeypatch, prefix: str = "", pause_db: float | None = -99.5,
           captures: dict[str, np.ndarray] | None = None, **result) -> dict:
    """`takes` are the copies; without `captures` each of them is as loud as its capture."""
    def load(recording, calibration=None):
        take = takes.get(recording.removeprefix(prefix)) if recording.startswith(prefix) else None
        return None if take is None else (take, take, SR)

    def load_capture(path, sr=SR):
        recording = path.stem.removeprefix(prefix)
        x = captures[recording] if captures else takes[recording] / 10.0 ** (-5.92 / 20.0)
        return x, x, SR

    monkeypatch.setattr(capture, "load_ur22_segment", load)
    monkeypatch.setattr(capture, "ur22_pause_rms_db", lambda recording, before_s: pause_db)
    monkeypatch.setattr(suite, "load_capture", load_capture)
    found = {"name": name, "objective_score": 9, **result}
    suite.score_ur22_semantic([found], CALIBRATION)
    return found


def test_every_single_test_has_its_own_recordings_and_a_verdict(monkeypatch):
    assert len(SINGLE) == 17
    recordings = suite.get_result_recording_map()
    for name in SINGLE:
        assert recordings[name][0] == name
        found = judged(name, {}, monkeypatch)
        assert found["ur22_score"] == 0.0 and name in found["ur22_detail"]
        quiet = judged(name, {r: np.random.default_rng(1).standard_normal(2 * SR) * 1e-5 for r in recordings[name]}, monkeypatch)
        assert quiet["ur22_score"] == 0.0 and "silent" in quiet["ur22_detail"]


@pytest.mark.parametrize("group", AGGREGATES)
def test_a_run_of_one_group_records_what_its_tests_are_compared_with(group):
    # Without its reference a test is red whatever the engine does.
    recorded = expand_test_filter({group})
    references = {RECORDINGS[name].analysis["reference"] for name in recorded if "reference" in (RECORDINGS[name].analysis or {})}
    assert references <= recorded


@pytest.mark.parametrize("gap_at_s, score", [(None, 9.0), (0.31, 3.0), (1.02, 3.0), (1.77, 3.0)])
def test_a_gap_in_the_copy_of_a_held_note_is_red(gap_at_s, score, monkeypatch):
    # A tenth of a second of two is 0.2 dB of level, which a copy may be off: only the windows of the analysis see it.
    name, whole = "ae_formant_stability", saw(130.813, 2.0)
    played = whole.copy()
    if gap_at_s is not None:
        played[int(gap_at_s * SR):int((gap_at_s + 0.1) * SR)] = 0.0
    found = judged(name, {name: copy_of(played)}, monkeypatch, captures={name: whole})
    assert found["ur22_score"] == score, found["ur22_detail"]
    assert ("dropouts=0" in found["ur22_detail"]) == (gap_at_s is None)


def test_the_pitch_and_the_decay_of_a_string_on_the_copy(monkeypatch):
    t = np.arange(int(1.4 * SR)) / SR
    for name, hz in (("ae_physical_pitch_c4", 261.626), ("ae_physical_pitch_c5", 523.251)):
        string = np.exp(-2.0 * t) * saw(hz, 1.4)
        assert judged(name, {name: copy_of(string)}, monkeypatch)["ur22_score"] == 9.0
        sharp = np.exp(-2.0 * t) * saw(hz * 2 ** (4.0 / 1200.0), 1.4)
        assert judged(name, {name: copy_of(sharp)}, monkeypatch)["ur22_score"] == 3.0
    held = saw(261.626, 2.2)
    fading = np.exp(-1.0 * np.arange(len(held)) / SR) * held
    assert judged("ae_physical_decay", {"ae_physical_decay": copy_of(fading)}, monkeypatch)["ur22_score"] == 9.0
    assert judged("ae_physical_decay", {"ae_physical_decay": copy_of(held)}, monkeypatch)["ur22_score"] == 3.0


@pytest.mark.parametrize("hz, bends, score", [
    (261.626, (), 9.0), (261.626, (0.8,), 3.0), (261.626, (0.1,), 3.0), (277.183, (), 3.0), (261.626 * 2 ** (20 / 1200), (), 3.0)])
def test_a_warp_that_does_something_or_another_pitch_is_red_on_the_copy(hz, bends, score, monkeypatch):
    name = "ae_pd_warp_bypass"
    takes = {name: copy_of(phase_distortion(hz, *bends), 3), "ae_pd_reference": copy_of(phase_distortion(261.626), 4)}
    found = judged(name, takes, monkeypatch)
    assert found["ur22_score"] == score, found["ur22_detail"]
    assert "partials are seen down to" in found["ur22_detail"]


def test_a_bypassed_warp_is_one_wherever_in_its_period_a_take_begins():
    whole, limit = phase_distortion(261.626, seconds=2.0), RECORDINGS["ae_pd_warp_bypass"].analysis["min_corr"]
    warped, n = phase_distortion(261.626, 0.1, seconds=2.0), int(1.5 * SR)
    for begin in range(0, 184, 8):
        assert spectral_corr(whole[:n], whole[begin:begin + n], SR) > limit
        assert spectral_corr(whole[:n], warped[begin:begin + n], SR) < limit


def test_a_copy_that_is_not_as_loud_as_its_capture_is_red(monkeypatch):
    name, sound = "ae_pd_warp_bypass", phase_distortion(261.626)
    reference, captures = "ae_pd_reference", {"ae_pd_warp_bypass": sound, "ae_pd_reference": sound}
    for gain_db, score in ((-5.92, 9.0), (-25.92, 0.0), (-6.92, 0.0)):
        takes = {name: copy_of(sound, 3, gain_db), reference: copy_of(sound, 4)}
        found = judged(name, takes, monkeypatch, captures=captures)
        assert found["ur22_score"] == score, found["ur22_detail"]
        # The reference beside it counts as much.
        found = judged(name, {name: takes[reference], reference: takes[name]}, monkeypatch, captures=captures)
        assert found["ur22_score"] == score, found["ur22_detail"]


@pytest.mark.parametrize("pause_db, why", [
    (-89.0, "-89.0 dBFS before the note"), (-111.0, "nothing was recorded"), (-200.0, "nothing was recorded"), (None, "could not be read")])
def test_a_loop_that_is_not_at_rest_is_not_judged(pause_db, why, monkeypatch):
    name, sound = "ae_pd_warp_bypass", phase_distortion(261.626)
    found = judged(name, {name: copy_of(sound, 3), "ae_pd_reference": copy_of(sound, 4)}, monkeypatch, pause_db=pause_db)
    assert found["ur22_score"] == 0.0 and "NOT JUDGED" in found["ur22_detail"] and why in found["ur22_detail"]


def test_two_spectra_with_next_to_nothing_over_the_noise_are_not_alike(monkeypatch):
    # Both stand at the floor nearly everywhere, and two floors are the same: correlation 1.
    name = "ae_pd_warp_bypass"
    t = np.arange(int(1.5 * SR)) / SR
    takes = {name: copy_of(3e-4 * np.sin(2 * np.pi * 261.626 * t), 3), "ae_pd_reference": copy_of(3e-4 * np.sin(2 * np.pi * 261.626 * t), 4)}
    found = judged(name, takes, monkeypatch)
    assert found["ur22_score"] == 0.0 and "over what the noise of the loop hides" in found["ur22_detail"]


@pytest.mark.parametrize("level", [0.005, 0.5])
def test_a_sound_of_few_partials_is_judged_all_the_same(level, monkeypatch):
    # The spectral oscillator's takes have 25 to 33 lines over the noise: a number of lines would pass none of them.
    name, t = "ae_pd_warp_bypass", np.arange(int(1.5 * SR)) / SR
    takes = {r: copy_of(level * np.sin(2 * np.pi * 261.626 * t), k) for k, r in enumerate((name, "ae_pd_reference"))}
    found = judged(name, takes, monkeypatch)
    assert found["ur22_score"] == 9.0, found["ur22_detail"]


def test_the_noise_is_read_in_the_pause_before_the_note(tmp_path, monkeypatch):
    # A note fading out, the loop at rest, the strike; the recording starts 0.8 s after that.
    rng = np.random.default_rng(1)
    left, right = (10.0 ** (-90.0 / 20.0) * rng.standard_normal(4 * SR) for _ in range(2))
    t = np.arange(4 * SR) / SR
    note = 0.1 * np.sin(2 * np.pi * 440.0 * t)
    sounds = np.where(t < 0.9, np.exp(-20.0 * t), 0.0) + np.where(t >= 1.5, 1.0, 0.0)
    session = np.stack([left + sounds * note, right + sounds * note], axis=1)
    raw = np.round(session * 2 ** 23).astype("<i4").reshape(-1, 1).view(np.uint8).reshape(-1, 4)[:, :3]
    path = tmp_path / "session.raw"
    path.write_bytes(raw.tobytes())
    monkeypatch.setattr(capture, "WAV_DIR", tmp_path)
    monkeypatch.setattr(capture, "_resolve_ur22_session_file", lambda: path)
    frame = int(2.3 * SR)
    monkeypatch.setattr(capture, "_UR22_ALIGNMENTS", {"a": type("At", (), {"frame": frame})(), "early": type("At", (), {"frame": SR})()})
    # The mean of two channels of independent noise is 3 dB under each.
    assert capture.ur22_pause_rms_db("a", 0.8) == pytest.approx(-93.0, abs=1.0)
    # The recording began later than asked for: what is taken for the pause reaches into the note.
    assert capture.ur22_pause_rms_db("a", 0.4) == pytest.approx(-93.0, abs=1.0)
    assert capture.ur22_pause_rms_db("early", 0.8) is None and capture.ur22_pause_rms_db("never read", 0.8) is None


@pytest.mark.parametrize("name", [n for n in SINGLE if (RECORDINGS[n].analysis or {}).get("min_diff_db")])
def test_a_control_without_effect_is_red_on_the_copy(name, monkeypatch):
    reference = RECORDINGS[name].analysis["reference"]
    plain = saw(261.626)
    # The noise of the loop is another one in each take: it must not count as the effect.
    still = judged(name, {name: copy_of(plain, 3), reference: copy_of(plain, 4)}, monkeypatch)
    assert still["ur22_score"] == 3.0, still["ur22_detail"]
    # Nor must what each copy may be off in its level, one up and one down.
    captures = {name: plain, reference: plain}
    apart = judged(name, {name: copy_of(plain, 3, -5.52), reference: copy_of(plain, 4, -6.32)}, monkeypatch, captures=captures)
    assert apart["ur22_score"] == 3.0, apart["ur22_detail"]
    moved = judged(name, {name: copy_of(saw(523.251), 3), reference: copy_of(plain, 4)}, monkeypatch)
    assert moved["ur22_score"] == 9.0, moved["ur22_detail"]


@pytest.mark.parametrize("name", ["ae_pd_character", "ae_formant_peaks"])
def test_a_bare_sine_has_no_character_and_no_formants_on_the_copy(name, monkeypatch):
    # The noise of the loop, 16000 bins of it, pulls the middle of a quiet spectrum up and has peaks of its own.
    t = np.arange(int(1.8 * SR)) / SR
    sine = judged(name, {name: copy_of(0.03 * np.sin(2 * np.pi * 261.626 * t))}, monkeypatch)
    assert sine["ur22_score"] == 3.0, sine["ur22_detail"]
    rich = judged(name, {name: copy_of(saw(261.626))}, monkeypatch)
    assert rich["ur22_score"] == 9.0, rich["ur22_detail"]


def material(moves: float, seconds: float = 1.8, level: float = 0.02, hz=tuple(SPECTRAL_PARTIALS_HZ)) -> np.ndarray:
    """What the spectral oscillator plays by itself, its level going up and down by `moves`, its partials at `hz`."""
    t = np.arange(int(seconds * SR)) / SR
    partials = sum(a * np.sin(2 * np.pi * f * t + phase) for a, f, phase in zip((0.55, 0.3, 0.15), hz, (0.0, 0.37, 1.11)))
    return level * partials * (1.0 + moves * np.sin(2 * np.pi * SR / 4096 * t))


def test_the_partials_of_the_spectral_oscillator_are_those_of_its_key():
    assert np.allclose(SPECTRAL_PARTIALS_HZ, [261.6256, 523.2511, 784.8767], atol=1e-3)


@pytest.mark.parametrize("hz, score", [
    (tuple(SPECTRAL_PARTIALS_HZ), 9.0),
    (tuple(f * 2 ** (5.0 / 1200) for f in SPECTRAL_PARTIALS_HZ), 9.0),
    (tuple(f * 2 ** (7.0 / 1200) for f in SPECTRAL_PARTIALS_HZ), 3.0),
    # One frame over and over: multiples of the rate of the frames. Frames 440 samples apart, played 512 apart.
    ((281.25, 562.5, 750.0), 3.0),
    (tuple(f * 440 / 512 for f in SPECTRAL_PARTIALS_HZ), 3.0),
    # Only the third is out of tune.
    ((*SPECTRAL_PARTIALS_HZ[:2], 750.0), 3.0)])
def test_a_spectral_oscillator_out_of_tune_is_red(hz, score, monkeypatch):
    name = "ae_spectral_reference"
    found = judged(name, {name: copy_of(material(0.176, hz=hz))}, monkeypatch)
    assert found["ur22_score"] == score, found["ur22_detail"]
    name = "ae_spectral_freeze"
    found = judged(name, {name: copy_of(material(0.0, hz=hz), 3), "ae_spectral_moving": copy_of(material(0.176), 4)}, monkeypatch)
    assert found["ur22_score"] == score, found["ur22_detail"]


def test_a_wrong_pitch_and_a_moving_level_are_told_apart(monkeypatch):
    name = "ae_spectral_freeze"
    low = tuple(f * 440 / 512 for f in SPECTRAL_PARTIALS_HZ)
    text = judged(name, {name: copy_of(material(0.0, hz=low), 3), "ae_spectral_moving": copy_of(material(0.176), 4)}, monkeypatch)["ur22_detail"]
    assert "224.8 Hz (-262.4 cents" in text and "strongest line beside them 225.0 Hz, 0.0 dB" in text, text
    text = judged(name, {name: copy_of(material(0.176), 3), "ae_spectral_moving": copy_of(material(0.176), 4)}, monkeypatch)["ur22_detail"]
    assert "261.6 Hz (" in text and "strongest line beside them 273.3 Hz" in text and "level of the first moves by 17." in text, text


@pytest.mark.parametrize("held, free, score", [
    (0.0, 0.176, 9.0), (0.176, 0.176, 3.0), (0.03, 0.176, 3.0), (0.0, 0.0, 3.0)])
def test_a_freeze_holds_what_moves_without_it(held, free, score, monkeypatch):
    # Not frozen, half frozen, and a material that never moved: then a hold shows nothing.
    name = "ae_spectral_freeze"
    found = judged(name, {name: copy_of(material(held), 3), "ae_spectral_moving": copy_of(material(free), 4)}, monkeypatch)
    assert found["ur22_score"] == score, found["ur22_detail"]


@pytest.mark.parametrize("hz", [2.0, 5.0, 23.4375, 93.75, 187.5])
def test_a_held_sound_that_flutters_is_red_at_any_speed(hz, monkeypatch):
    # 93.75 and 187.5 Hz are the rates at which the vocoder takes a new frame at 48 kHz.
    name, t = "ae_spectral_freeze", np.arange(int(1.8 * SR)) / SR
    for share, score in ((0.15, 3.0), (0.02, 3.0), (0.005, 9.0)):
        held = material(0.0) * (1.0 + share * np.sin(2 * np.pi * hz * t))
        found = judged(name, {name: copy_of(held, 3), "ae_spectral_moving": copy_of(material(0.176), 4)}, monkeypatch)
        assert found["ur22_score"] == score, (share, found["ur22_detail"])


def test_the_genome_on_the_copy(monkeypatch):
    name, hz = "ae_genetic_partials", 440.0 * 2.0 ** (-9.0 / 12.0)
    tone = 0.03 * genome_model.tone(hz, SR, 1.0)
    assert judged(name, {name: copy_of(tone)}, monkeypatch)["ur22_score"] == 9.0
    bent = tone + 0.003 * np.sin(2 * np.pi * 5.0 * hz * np.arange(len(tone)) / SR)
    assert judged(name, {name: copy_of(bent)}, monkeypatch)["ur22_score"] == 3.0


def test_the_copy_of_a_run_over_the_ui_is_found_and_the_lower_verdict_stands(monkeypatch):
    name = "ae_pd_signal"
    takes = {name: copy_of(saw(261.626))}
    found = judged(name, takes, monkeypatch, prefix="ui_", ur22_recordings=[{"name": "ui_" + name}], ur22_verify_score=7.5)
    assert found["ur22_score"] == 7.5 and "health" in found["ur22_detail"]


def test_the_level_of_the_captures_is_no_effect_on_the_copies(monkeypatch):
    # The copies are alike, and the captures 0.8 dB apart: each copy 0.4 dB beside its own, which is allowed. Their level
    # was counted as a difference of the copies, and a control that changed nothing there passed at 0.75.
    sound, up = saw(261.626), 10.0 ** (0.4 / 20.0)
    for name in ("ae_granular_size", "ae_spectral_blur"):
        reference = RECORDINGS[name].analysis["reference"]
        found = judged(name, {name: copy_of(sound, 3), reference: copy_of(sound, 4)}, monkeypatch,
                       captures={name: sound * up, reference: sound / up})
        assert found["ur22_score"] == 3.0, found["ur22_detail"]


def test_what_nobody_hears_does_not_set_two_copies_apart():
    # An interface's noise stands up to 20 dB higher under 20 Hz, another one in every take.
    sound, noise_rms = saw(261.626), 10.0 ** ((-99.5 + 5.92 + 0.5) / 20.0)
    f = np.fft.rfftfreq(len(sound), 1.0 / SR)
    takes = []
    for seed in (5, 6):
        rumble = np.fft.rfft(np.random.default_rng(seed).standard_normal(len(sound))) * ((f < 19.0) | (f > 21_000.0))
        takes.append(copy_of(sound, seed, 0.0) + 10.0 ** (-73.0 / 20.0) * np.fft.irfft(rumble, len(sound)))
    assert difference_score_db(*takes, SR, noise_rms) < 0.2
