"""The taste gate compares a golden patch with its baseline, and a baseline is a sound (#487)."""
import json
from types import SimpleNamespace

import numpy as np
import pytest

from audio_ears.analyzers.objective import band_levels_db
from audio_ears.core import baselines
from audio_ears.suites import filters, golden_runner
from audio_ears.suites.filters import NOT_A_SOUND_DB, judge_against_baseline

BANDS = [-60.0, -40.0, -20.0, -8.0, -3.0, -6.0, -10.0, -14.0, -18.0, -22.0, -26.0, -30.0,
         -34.0, -38.0, -42.0, -46.0, -50.0, -54.0, -58.0, -62.0, -66.0, -70.0, -74.0]
PATCH = {"rms": -23.1, "centroid": 165.0, "flatness": 0.3423, "bands_db": BANDS}
SILENCE = {"rms": -200.0, "centroid": 0.0, "flatness": 1.000001}


@pytest.fixture(autouse=True)
def approved(monkeypatch):
    """Every file here counts as approved; what the registry asks is in test_baseline_registry.py."""
    monkeypatch.setattr(baselines, "unapproved", lambda path: None)


def test_a_run_without_a_baseline_writes_none_and_compares_nothing(tmp_path):
    path = tmp_path / "bass.json"
    for _ in range(2):  # the second run used to pass against the first
        verdict = judge_against_baseline(dict(PATCH), path)
        assert not verdict["passed"] and verdict["score"] == 0
        assert verdict["not_checked"] == "no baseline" and verdict["note"] == "not checked: no baseline"
        assert list(tmp_path.iterdir()) == []


def test_silence_is_never_stored_as_a_baseline(tmp_path):
    # What happened on 2026-11-17: the capture failed, the suite analysed zeros and kept them.
    path = tmp_path / "bass.json"
    verdict = judge_against_baseline(SILENCE, path)
    assert not verdict["passed"] and verdict["score"] == 0
    assert "nothing was recorded" in verdict["note"]
    assert not path.exists()


def test_a_baseline_of_silence_is_named_not_compared_with(tmp_path):
    # The files that were on the laptop and went to the appliance with every run.
    path = tmp_path / "bass.json"
    path.write_text(json.dumps(SILENCE))
    verdict = judge_against_baseline(PATCH, path)
    assert not verdict["passed"] and verdict["score"] == 0
    assert "is silence" in verdict["note"]
    assert json.loads(path.read_text()) == SILENCE  # nothing is overwritten on its own


def test_same_patch_passes_and_a_drift_is_a_drift(tmp_path):
    path = tmp_path / "bass.json"
    path.write_text(json.dumps(PATCH))
    same = judge_against_baseline(dict(PATCH), path)
    assert same["passed"] and same["score"] == 10
    # 3 dB and 500 Hz used to pass: a level 1.9 dB down and the centroid of
    # a bass at 400 Hz for 165 (+1530 cents) passed with 8 (#538, A10).
    assert not judge_against_baseline(dict(PATCH, rms=-25.0), path)["passed"]
    assert not judge_against_baseline(dict(PATCH, centroid=400.0), path)["passed"]
    far = judge_against_baseline(dict(PATCH, rms=-32.1), path)  # the level of a voice moved by 9 dB
    assert not far["passed"] and far["score"] == 5 and "DRIFT" in far["note"]
    assert json.loads(path.read_text()) == PATCH


def test_the_bounds_and_their_grades(tmp_path):
    path = tmp_path / "bass.json"
    path.write_text(json.dumps(PATCH))
    assert judge_against_baseline(dict(PATCH, rms=-23.5), path)["score"] == 10      # 0.4 dB
    assert judge_against_baseline(dict(PATCH, rms=-23.8), path)["score"] == 9       # 0.7 dB
    assert judge_against_baseline(dict(PATCH, centroid=165.0 * 2 ** (40 / 1200)), path)["score"] == 9
    assert not judge_against_baseline(dict(PATCH, centroid=165.0 * 2 ** (60 / 1200)), path)["passed"]


def test_the_shape_is_judged_where_the_centroid_does_not_see_it(tmp_path):
    # One band 3 dB up, its neighbour 3 dB down: the centroid hardly moves.
    path = tmp_path / "bass.json"
    path.write_text(json.dumps(PATCH))
    tilted = list(BANDS)
    tilted[3] += 3.0
    tilted[5] -= 3.0
    verdict = judge_against_baseline(dict(PATCH, bands_db=tilted), path)
    assert not verdict["passed"] and abs(verdict["drift"]["shape_db"] - 3.0) < 1e-9
    # Bands more than 40 dB under the strongest are not judged.
    quiet = list(BANDS)
    quiet[-1] += 10.0
    assert judge_against_baseline(dict(PATCH, bands_db=quiet), path)["passed"]


def test_a_baseline_without_band_levels_gives_no_verdict(tmp_path):
    path = tmp_path / "bass.json"
    old = {k: v for k, v in PATCH.items() if k != "bands_db"}
    path.write_text(json.dumps(old))
    verdict = judge_against_baseline(dict(PATCH), path)
    assert not verdict["passed"] and "no band levels" in verdict["note"]


def test_the_floor_is_far_below_a_voice():
    # A plain voice has an RMS of -17 dBFS; the quietest golden patch about -30.
    assert NOT_A_SOUND_DB <= -70.0


def test_a_phrase_is_planned_ahead_and_no_note_waits_for_python(monkeypatch):
    """Python slept between the notes: the chord of the pad was held for 2.9 s in one take and 3.2 s in the next."""
    plans, silence = [], np.zeros(48000, np.float32)

    class Adapter:
        fixture, internal_mode, ws_send = {}, True, None
        ready = staticmethod(lambda: [])
        play_plan = staticmethod(lambda groups: plans.append(groups) or True)
        note_on = note_on_many = staticmethod(lambda *a: pytest.fail("a note was sent by the clock of Python"))

        def __getattr__(self, name):
            return lambda *args, **kwargs: None
    from audio_ears.core import capture
    lengths = []
    monkeypatch.setattr(capture, "record_raw", lambda send, name, dur: lengths.append(dur))
    monkeypatch.setattr(filters, "load_capture", lambda path: (silence, silence, 48000))
    monkeypatch.setattr(filters.take_events, "fetch", lambda run_id, folder, name: None)
    for module in (filters, golden_runner):
        monkeypatch.setattr(module, "time", SimpleNamespace(sleep=lambda s: None, time=lambda: 0.0))
    filters.run_taste_gate(Adapter(), {})
    bass, _again, lead, _again, pad, _again = plans
    assert [(kind, round(at, 3), notes) for kind, at, _velocity, notes in bass[:4]] == [
        ("on", 0.0, [36]), ("off", 0.2, [36]), ("on", 0.22, [43]), ("off", 0.42, [43])]
    assert [notes for kind, _at, _velocity, notes in lead if kind == "on"] == [[60], [62], [63], [67], [63], [60]]
    chord = [note for note, _ms in filters.GOLDEN_PATCHES["pad"]["phrase"]]
    assert [(kind, sorted(notes)) for kind, _at, _velocity, notes in pad] == [("on", sorted(chord)), ("off", sorted(chord))]
    # Each take runs on for at least a second after its last note.
    assert all(length >= plan[-1][1] + 1.0 for length, plan in zip(lengths, plans))


def test_a_take_is_judged_from_its_first_sound_however_long_it_waited_for_it():
    sr = 48000
    t = np.arange(int(0.2 * sr)) / sr
    notes = [np.exp(-12.0 * t) * sum(np.sin(2.0 * np.pi * hz * k * t) / k for k in range(1, 30)) for hz in (65.4, 98.0, 130.8, 65.4)]
    phrase = np.concatenate([*notes, np.zeros(2 * sr)]).astype(np.float32)
    takes = [np.concatenate([np.zeros(wait, np.float32), phrase]) for wait in (12113, 13596, 15867)]
    shapes = [band_levels_db(filters.from_the_first_sound(take, sr, 1.8), sr) for take in takes]
    assert shapes[0] == shapes[1] == shapes[2]
    # With the wait in them the same takes are not the same.
    whole = np.array([band_levels_db(take, sr) for take in takes])
    assert np.ptp(whole, axis=0)[whole.max(axis=0) > whole.max() - 40.0].max() > 0.5
    with pytest.raises(RuntimeError, match="ends 0.20 s before its phrase has died away"):
        filters.from_the_first_sound(takes[0][:-int(1.2 * sr)], sr, 1.8)
    assert len(filters.from_the_first_sound(np.zeros(sr, np.float32), sr, 1.8)) == sr  # silence stays, and is told below


def test_a_sound_that_comes_late_after_its_note_is_another_sound(tmp_path):
    sr, struck = 48000, 12000
    tone = np.sin(2.0 * np.pi * 220.0 * np.arange(sr) / sr + 0.5).astype(np.float32)

    def print_of(late_ms, wait=0, **notes):
        take = np.concatenate([np.zeros(wait + struck + round(late_ms * sr / 1000.0), np.float32), tone])
        events = {"sample_rate": sr, "dropped": 0, "events": [
            {"kind": "note_off", "note": 60, "frame": 5}, {"kind": "note_on", "note": 64, "frame": wait + struck + 9600},
            {"kind": "note_on", "note": 60, "frame": wait + struck}], **notes}
        return dict(PATCH, onset_ms=filters.onset_ms(take, sr, events))

    path = tmp_path / "bass.json"
    path.write_text(json.dumps(print_of(0.0)))
    # The wait before the first note is no part of it, the wait after it is.
    assert judge_against_baseline(print_of(0.0, wait=3000), path)["score"] == 10
    assert judge_against_baseline(print_of(1.5), path)["score"] == 9
    one_block = judge_against_baseline(print_of(128 / 48.0), path)
    assert not one_block["passed"] and one_block["score"] == 5 and "onset 2.67 ms DRIFT" in one_block["note"]
    late = judge_against_baseline(print_of(20.0), path)
    assert not late["passed"] and late["score"] == 5 and "onset 20.00 ms DRIFT" in late["note"]
    # Not known when the note was struck: no verdict, and no baseline is made of it.
    for unknown in (print_of(0.0, events=[]), print_of(0.0, dropped=1), dict(PATCH, onset_ms=filters.onset_ms(tone, sr, None))):
        verdict = judge_against_baseline(unknown, path)
        assert not verdict["passed"] and "is not known" in verdict["not_checked"]
    path.write_text(json.dumps(PATCH))
    assert "has no onset" in judge_against_baseline(print_of(0.0), path)["not_checked"]


def test_notes_held_too_short_are_another_sound(tmp_path):
    """Every note 30 % shorter moved the level by 0.64 dB and the bands by 0.89 dB at the most: it passed."""
    sr = 48000

    def print_of(held_s, wait=0):
        t = np.arange(int(sr * 1.5)) / sr
        level = np.where(t < held_s, 1.0, np.exp(-(t - held_s) / 0.02))
        take = np.concatenate([np.zeros(wait, np.float32), (level * np.sin(2.0 * np.pi * 220.0 * t + 0.5)).astype(np.float32)])
        return dict(PATCH, length_ms=filters.length_ms(take, sr))

    path = tmp_path / "bass.json"
    path.write_text(json.dumps(print_of(1.0)))
    assert judge_against_baseline(print_of(1.0, wait=3000), path)["score"] == 10
    assert judge_against_baseline(print_of(0.98), path)["score"] == 9
    for held_s in (0.7, 0.96, 1.04):
        verdict = judge_against_baseline(print_of(held_s), path)
        assert not verdict["passed"] and verdict["score"] == 5 and "length" in verdict["note"]
    path.write_text(json.dumps(PATCH))
    assert "has no length" in judge_against_baseline(print_of(1.0), path)["not_checked"]
    assert filters.length_ms(np.zeros(sr, np.float32), sr) == 0.0


def test_each_note_of_a_phrase_is_judged(tmp_path):
    """One print of the whole phrase does not know its notes: swapped, left out or let go too early, they passed."""
    sr = 48000
    pattern = filters.taste_pattern("bass")
    keys = [note for note, _ms in filters.GOLDEN_PATCHES["bass"]["phrase"]]

    def print_of(keys, held_s=0.2, attack_s=0.0):
        phrase = np.zeros(round(sr * pattern["heard_s"]), np.float64)
        for i, key in enumerate(keys):
            if key is None:
                continue
            last = i == len(keys) - 1
            t = np.arange(round(sr * (1.4 if last else 0.22))) / sr
            level = np.where(t < (0.4 if last else held_s), 1.0, np.exp(-(t - (0.4 if last else held_s)) / 0.01))
            if attack_s:
                level *= np.minimum(t / attack_s, 1.0)
            hz, begin = 440.0 * 2.0 ** ((key - 69) / 12.0), round(sr * 0.22 * i)
            tone = sum(np.sin(2.0 * np.pi * hz * k * t + 0.5) / k for k in range(1, 40))
            phrase[begin:begin + len(t)] += (level * tone)[:len(phrase) - begin]
        return {**filters.spectral_print(phrase, sr), "notes": filters.note_prints(phrase, sr, pattern)}

    path = tmp_path / "bass.json"
    path.write_text(json.dumps(print_of(keys)))
    same = judge_against_baseline(print_of(keys), path)
    assert same["score"] == 10 and len(same["drift"]["notes"]) == 6 and "of its notes the furthest off" in same["note"]
    swapped = [keys[1], keys[0], *keys[2:]]
    for wrong in (print_of(swapped), *(print_of([*keys[:i], None, *keys[i + 1:]]) for i in range(6)),
                  print_of(keys, held_s=0.14), print_of(keys, attack_s=0.06)):
        verdict = judge_against_baseline(wrong, path)
        assert not verdict["passed"] and verdict["score"] == 5 and verdict["note"].endswith("DRIFT")
        json.dumps(verdict, allow_nan=False)  # a note that is silent has no centroid: no `inf` in the results
    assert "; note 3 is missing; of its notes" in judge_against_baseline(print_of([*keys[:2], None, *keys[3:]]), path)["note"]
    path.write_text(json.dumps(print_of([*keys[:2], None, *keys[3:]])))
    assert "; note 3 sounds, in the baseline it is silent" in judge_against_baseline(print_of(keys), path)["note"]
    assert judge_against_baseline(print_of([*keys[:2], None, *keys[3:]]), path)["score"] == 10
    path.write_text(json.dumps(print_of(keys)))
    # As the whole phrase alone, the swap is not even a drift.
    whole = dict(print_of(swapped))
    del whole["notes"]
    assert judge_against_baseline(whole, path)["passed"]
    # A baseline without them, or of another phrase, is none for this one.
    for other in ({}, {"notes": print_of(keys)["notes"][:5]}):
        path.write_text(json.dumps({**PATCH, **other}))
        assert "has not the notes" in judge_against_baseline(print_of(keys), path)["not_checked"]
    assert filters.note_prints(np.zeros(sr, np.float32), sr, pattern) == []
