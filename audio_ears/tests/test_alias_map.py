"""The alias map of the quality meter: its cells, the comparison with the shipped map and the order of the tiers."""
import json
import math

import numpy as np
import pytest

from audio_ears.core.reading import judge
from audio_ears.suites import alias_map


def full_map(value=-70.0, tiers_step=0.0):
    out: dict = {}
    for stage, amount, _ in alias_map.stages():
        out.setdefault(stage, {})[f"{amount:g}"] = {tier: {str(note): value - i * tiers_step for note in alias_map.NOTES}
                                                    for i, tier in enumerate(alias_map.TIERS)}
    return out


def test_every_cell_has_a_take_of_its_own():
    assert len(alias_map.ALL_TAKES) == len(set(alias_map.ALL_TAKES))
    # saw, 5 amounts of the fold, 2 of the other warps, 7 shapers x 2 drives; 3 tiers; 8 notes
    assert len(alias_map.ALL_TAKES) == (1 + 5 + 2 * 2 + 7 * 2) * 3 * 8
    # between: 3 warps and 7 shapers once; 3 tiers; 3 notes; none of them a cell of the map
    assert len(alias_map.BETWEEN_TAKES) == (3 + 7) * 3 * 3 and not set(alias_map.BETWEEN_TAKES) & set(alias_map.ALL_TAKES)


def test_a_map_that_agrees_scores_ten(monkeypatch, tmp_path):
    cells = full_map(-70.0, 10.0)
    monkeypatch.setattr(alias_map, "MAP_PATH", tmp_path / "alias-map.json")
    alias_map.write_map(cells)
    result = judge("1-MapHolds", "quality", alias_map._against_shipped(cells) + alias_map._tier_order(cells))
    assert result["objective_score"] == 10, result["detail"]


def test_a_cell_off_by_eight_db_fails_and_is_named(monkeypatch, tmp_path):
    cells = full_map(-70.0, 10.0)
    monkeypatch.setattr(alias_map, "MAP_PATH", tmp_path / "alias-map.json")
    alias_map.write_map(cells)
    moved = json.loads(json.dumps(cells))
    moved["dist_fuzz"]["0.9"]["eco"]["108"] = -62.0 + 0.0  # shipped -70, measured -62
    readings = alias_map._against_shipped(moved)
    result = judge("1-MapHolds", "quality", readings)
    assert result["objective_score"] < 9
    assert "dist_fuzz 0.9 eco note 108" in readings[0].hint


def test_a_higher_tier_that_folds_back_more_fails():
    cells = full_map(-70.0, 10.0)
    cells["warp_fold"]["1"]["ultra"]["96"] = -55.0  # high is -80 there
    result = judge("1-MapHolds", "quality", alias_map._tier_order(cells))
    assert result["objective_score"] < 9


def test_without_a_shipped_map_nothing_passes(monkeypatch, tmp_path):
    monkeypatch.setattr(alias_map, "MAP_PATH", tmp_path / "none.json")
    readings = alias_map._against_shipped(full_map())
    assert math.isnan(readings[0].measured)
    assert judge("1-MapHolds", "quality", readings)["objective_score"] < 9


def test_a_take_that_is_missing_is_a_cell_without_value_not_a_crash():
    from audio_ears.core.checks import MissingTake

    class NoTakes:
        def mono(self, name):
            raise MissingTake(name)

    cells = alias_map.measure(NoTakes())
    assert cells["saw"]["0"]["eco"]["60"] is None
    assert all(check.not_over_the_loop for check in alias_map.CHECKS)


LINE_DB = -42.0


def low_note(note, seconds, sr=48000, line_hz=None):
    """All partials under 23.9 kHz, each as strong (their sum in closed form), and a line LINE_DB under them."""
    turn = 2 * np.pi * 440.0 * 2.0 ** ((note - 69) / 12.0) * (np.arange(int((seconds + 1.0) * sr)) / sr) + 0.1
    count = int(23900 // (440.0 * 2.0 ** ((note - 69) / 12.0)))
    half = np.sin(turn / 2)
    half = np.where(np.abs(half) < 1e-9, 1e-9, half)
    x = np.sin((count + 0.5) * turn) / (2 * half) - 0.5
    line = np.sqrt(count) * 10 ** (LINE_DB / 20)
    return x + (line * np.sin(2 * np.pi * line_hz * np.arange(len(x)) / sr) if line_hz else 0.0)


@pytest.mark.parametrize("line_hz", [743.0, 5021.0, 17022.0])  # 22.7, 153.5 and 520.5 times the note
def test_a_line_between_the_harmonics_of_the_lowest_note_is_seen(line_hz):
    note = alias_map.NOTES[0]
    x = low_note(note, alias_map.tone_s(note), line_hz=line_hz)
    assert alias_map.folded_db(x, 48000, note) == pytest.approx(LINE_DB, abs=0.5)


def test_a_take_too_short_to_see_between_the_harmonics_has_no_value(monkeypatch):
    monkeypatch.setattr(alias_map, "tone_s", lambda _note: 1.0)
    with pytest.raises(ValueError, match="of the band lies between the harmonics of note 24"):
        alias_map.folded_db(low_note(24, 1.0, line_hz=743.0), 48000, 24)


def test_a_cell_in_which_a_line_just_over_it_is_not_found_has_no_value(monkeypatch):
    # The share of the band alone would let this one through: 1 s of C2 sees half of it.
    monkeypatch.setattr(alias_map, "tone_s", lambda _note: 1.0)
    monkeypatch.setattr(alias_map, "SEEN", 0.0)
    with pytest.raises(ValueError, match="note 36: a line 3 dB over the .* dB read is not found at"):
        alias_map.folded_db(low_note(36, 1.0, line_hz=5003.0), 48000, 36)


@pytest.mark.parametrize("beside", [0.2, 0.5, 0.8])
@pytest.mark.parametrize("near_hz", [1000.0, 19000.0])
def test_a_line_already_there_does_not_hide_the_planted_one(near_hz, beside):
    # It lies exactly where one is planted: in one of the two ways they add.
    hz = 440.0 * 2.0 ** ((60 - 69) / 12.0)
    x = low_note(60, 1.0, line_hz=(near_hz // hz + beside) * hz)
    assert alias_map.folded_db(x, 48000, 60) == pytest.approx(LINE_DB, abs=0.5)


def others(monkeypatch, tmp_path, engine):
    """The verdict on the other oscillators; `engine`: (what plays, tier, key) -> what it folds back, dB."""
    cells = full_map(-70.0, 10.0)
    cells["warp_bitcrush"]["1"]["eco"] = {str(note): -30.0 for note in alias_map.NOTES}
    cells["warp_fold"]["0.7"]["eco"]["108"] = -50.0
    monkeypatch.setattr(alias_map, "MAP_PATH", tmp_path / "alias-map.json")
    alias_map.write_map(cells)
    monkeypatch.setattr(alias_map, "piece", lambda mono, sr, seconds: mono)
    monkeypatch.setattr(alias_map, "_hidden_at", lambda *_: None)
    asked = []
    monkeypatch.setattr(alias_map, "between_harmonics", lambda name, sr, hz, **_size: asked.append((name, hz)) or {
        "sum_db": engine(*name[3:].rsplit("_", 2)), "seen": 0.9})
    takes = type("Takes", (), {"mono": staticmethod(lambda name: (name, 48000))})
    return judge("3-OtherOscillators", "quality", alias_map.judge_others(takes)), asked


def as_shown(what, tier, key):
    if what == "osc2_bitcrush":
        return -30.0  # at 1x in every tier
    return -50.0 if (what, tier, key) == ("octave_up_fold", "eco", "n96") else {"eco": -70.0, "high": -80.0, "ultra": -90.0}[tier]


def test_the_other_oscillators_as_shown_score_ten(monkeypatch, tmp_path, capsys):
    result, asked = others(monkeypatch, tmp_path, as_shown)
    assert result["objective_score"] == 10, result["detail"]
    # An octave up it is judged at the note that sounds: between the harmonics of that one.
    assert dict(asked)["am_octave_up_fold_eco_n60"] == pytest.approx(2 * dict(asked)["am_osc2_fold_eco_n60"])
    assert "osc2_fold: the meter over the engine by at most 0.0 dB" in capsys.readouterr().out


@pytest.mark.parametrize("what", ["osc2_fold", "osc2_bitcrush", "square_fold", "square_fuzz", "octave_up_fold"])
def test_an_oscillator_that_folds_back_more_than_shown_fails(monkeypatch, tmp_path, what):
    result, _ = others(monkeypatch, tmp_path, lambda name, tier, key: as_shown(name, tier, key) + (7.0 if (name, tier) == (what, "high") else 0.0))
    assert result["objective_score"] < 9


def test_no_cell_to_compare_is_no_order_of_the_tiers():
    assert judge("1-MapHolds", "quality", alias_map._tier_order({}))["objective_score"] < 9


def test_the_map_names_its_engine(monkeypatch, tmp_path):
    """The written map says which engine measured it."""
    from audio_ears.core import engine_info as info
    monkeypatch.setattr(alias_map, "MAP_PATH", tmp_path / "alias-map.json")
    monkeypatch.setattr(info, "engine_info", lambda *a, **k: {"build": "ReleaseFast", "commit": "abc123", "built": 1})
    monkeypatch.setenv("ALIAS_MAP_WRITE", "1")
    alias_map._against_shipped(full_map(-70.0, 10.0))
    written = json.loads((tmp_path / "alias-map.json").read_text())
    assert written["engine"] == {"build": "ReleaseFast", "commit": "abc123", "built": 1}


def between_map(value):
    return {stage: {f"{amount:g}": {tier: {str(note): value for note in alias_map.BETWEEN_NOTES} for tier in alias_map.TIERS}}
            for stage, amount, _ in alias_map.between()}


def test_between_two_notes_the_meter_shows_the_louder_one_and_a_line_between_two_amounts():
    cells = full_map(-70.0)
    cells["warp_fold"]["0.5"]["eco"]["90"], cells["warp_fold"]["0.5"]["eco"]["96"] = -60.0, -50.0
    cells["warp_fold"]["0.7"]["eco"]["90"], cells["warp_fold"]["0.7"]["eco"]["96"] = -40.0, -44.0
    assert alias_map.shown_db(cells, "warp_fold", 0.5, "eco", 93) == -50.0
    assert alias_map.shown_db(cells, "warp_fold", 0.5, "eco", 90) == -60.0
    assert abs(alias_map.shown_db(cells, "warp_fold", 0.6, "eco", 93) - -45.0) < 1e-9
    assert alias_map.shown_db(cells, "dist_tube", 1.0, "eco", 96) == -70.0  # over the last drive: that one
    assert alias_map.shown_db(cells, "dist_tube", 0.9, "eco", 109) is alias_map.shown_db(cells, "dist_tube", 0.9, "eco", 23) is None


def test_the_file_lists_the_notes_in_their_order(monkeypatch, tmp_path):
    """Sorted as text 108 came before 60, and was read for it."""
    monkeypatch.setattr(alias_map, "MAP_PATH", tmp_path / "alias-map.json")
    alias_map.write_map(full_map())
    assert [int(note) for note in json.loads((tmp_path / "alias-map.json").read_text())["map"]["saw"]["0"]["eco"]] == list(alias_map.NOTES)


def test_the_engine_louder_than_shown_between_the_cells_fails_and_is_named():
    shipped = full_map(-70.0)
    assert judge("2-MapBetween", "quality", alias_map._between(between_map(-72.0), shipped, "x"))["objective_score"] == 10
    louder = between_map(-72.0)
    louder["warp_fold"]["0.6"]["high"]["105"] = -62.0
    readings = alias_map._between(louder, shipped, "x")
    assert judge("2-MapBetween", "quality", readings)["objective_score"] < 9
    assert "warp_fold 0.6 high note 105" in readings[0].hint


def test_a_cell_the_map_lacks_between_fails():
    shipped = full_map(-70.0)
    shipped["dist_tape"]["0.9"]["eco"]["108"] = None
    readings = alias_map._between(between_map(-72.0), shipped, "x")
    assert readings[-1].what == "cells without a value" and readings[-1].score < 9


def test_a_map_that_shows_too_much_fails_as_well():
    """Raised by 12 dB it never shows too little; the cells themselves are held both ways."""
    measured, raised = full_map(-70.0), full_map(-58.0)
    assert judge("2-MapBetween", "quality", alias_map._between(between_map(-72.0), raised, "x"))["objective_score"] == 10
    with pytest.MonkeyPatch.context() as patch:
        patch.setattr(alias_map, "_shipped", lambda: {"map": raised})
        assert judge("1-MapHolds", "quality", alias_map._against_shipped(measured))["objective_score"] < 9
        patch.setattr(alias_map, "_shipped", lambda: {"map": measured})
        assert judge("1-MapHolds", "quality", alias_map._against_shipped(measured))["objective_score"] == 10


def test_between_two_cells_the_meter_never_shows_more_than_the_loudest_beside_it():
    cells = full_map(-70.0)
    for i, (amount, note) in enumerate((a, n) for a in ("0.5", "0.7") for n in ("90", "96")):
        cells["warp_fold"][amount]["eco"][note] = -60.0 + 5.0 * i
    for amount in (0.5, 0.55, 0.6, 0.65, 0.7):
        for note in range(90, 97):
            beside = [cells["warp_fold"][a]["eco"][n] for a in ("0.5", "0.7") for n in ("90", "96")]
            assert min(beside) <= alias_map.shown_db(cells, "warp_fold", amount, "eco", note) <= max(beside)
