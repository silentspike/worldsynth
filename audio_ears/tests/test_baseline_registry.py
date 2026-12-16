"""A baseline counts when the registry approved this very file; the files themselves lie outside the repository."""
import json
import sys

import pytest
import yaml

from audio_ears.core import baselines
from audio_ears.suites.filters import judge_against_baseline

SOUND = {"rms": -23.1, "centroid": 165.0, "flatness": 0.3, "bands_db": [-8.0, -3.0, -6.0, -10.0]}
KEPT = {**SOUND, "engine_commit": "0123456789ab", "recorded": "2026-12-16"}
HEAD = "# The rules of the registry.\n"


@pytest.fixture
def bass(tmp_path, monkeypatch):
    """A recorded baseline, and a registry that knows only another one."""
    monkeypatch.setattr(baselines, "REGISTRY", tmp_path / "registry.yaml")
    other = {"patch_id": "lead", "baseline_file": "baselines/lead.json", "file_hash": "sha256:00", "approved_by": "someone"}
    baselines.REGISTRY.write_text(HEAD + yaml.safe_dump({"version": "1.0", "baselines": [other]}))
    path = tmp_path / "baselines" / "bass.json"
    path.parent.mkdir()
    path.write_text(json.dumps(KEPT))
    return path


def entries() -> dict:
    known = yaml.safe_load(baselines.REGISTRY.read_text())["baselines"]
    by_name = {e["baseline_file"]: e for e in known}
    assert len(by_name) == len(known), "a file is entered twice"
    return by_name


def test_a_file_the_registry_does_not_know_is_not_compared_with(bass):
    verdict = judge_against_baseline(SOUND, bass)
    assert not verdict["passed"] and verdict["not_checked"] == "baselines/bass.json is not in the registry of baselines"


def test_an_approved_one_is_and_a_file_put_in_its_place_is_not(bass):
    assert baselines.approve([bass], "a test") == ["baselines/bass.json"]
    assert judge_against_baseline(SOUND, bass)["score"] == 10
    louder = {**KEPT, "rms": -20.0}
    bass.write_text(json.dumps(louder))  # the engine drifted by 3 dB, and so did the file
    verdict = judge_against_baseline({**SOUND, "rms": -20.0}, bass)
    assert not verdict["passed"] and "is not the file that was approved" in verdict["not_checked"]


def test_one_that_waits_for_approval_is_not_compared_with(bass):
    baselines.approve([bass], "pending")
    assert judge_against_baseline(SOUND, bass)["not_checked"] == "baselines/bass.json waits for approval"


def test_an_entry_names_the_engine_the_day_and_the_checksum_and_takes_the_place_of_the_old_one(bass):
    baselines.approve([bass], "the first time")
    bass.write_text(json.dumps({**KEPT, "engine_commit": "ba9876543210"}))
    baselines.approve([bass], "the second time")
    assert baselines.REGISTRY.read_text().startswith(HEAD)
    known = entries()
    assert sorted(known) == ["baselines/bass.json", "baselines/lead.json"]
    entry = known["baselines/bass.json"]
    assert (entry["suite"], entry["engine_commit"], entry["recorded"], entry["approved_by"], entry["file_hash"]) == (
        "taste", "ba9876543210", "2026-12-16", "the second time", baselines.checksum(bass))


def test_a_file_that_names_no_engine_is_refused_and_nothing_is_entered(bass):
    old = bass.with_name("pad.json")
    old.write_text(json.dumps(SOUND))
    with pytest.raises(ValueError, match="--new-baselines"):
        baselines.approve([bass, old], "a test")
    assert sorted(entries()) == ["baselines/lead.json"]


def test_the_command_enters_what_was_recorded_and_leaves_the_rest(bass, tmp_path, monkeypatch, capsys):
    (bass.parent / "regression").mkdir()
    for name in ("gp_one_dry.json", "regression/acid.json"):
        (bass.parent / name).write_text(json.dumps(KEPT))
    bass.with_name("old.json").write_text(json.dumps(SOUND))
    monkeypatch.setattr(baselines, "FOLDER", bass.parent)
    monkeypatch.setattr(sys, "argv", ["baselines", "--approve", "measured twice"])
    baselines.main()
    assert "3 entered" in capsys.readouterr().out
    assert {n: e.get("suite") for n, e in entries().items()} == {
        "baselines/lead.json": None, "baselines/bass.json": "taste", "baselines/gp_one_dry.json": "golden",
        "baselines/regression/acid.json": "regression"}


def test_the_registry_of_this_repository_names_each_file_once_with_a_checksum():
    known = yaml.safe_load(baselines.REGISTRY.read_text())["baselines"]
    names = [e["baseline_file"] for e in known]
    assert len(names) == len(set(names)) and all(n.startswith("baselines/") for n in names)
    assert all(len(e["file_hash"]) == 71 and e["file_hash"].startswith("sha256:") for e in known)
