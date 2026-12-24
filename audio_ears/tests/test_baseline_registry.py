"""A baseline counts when the registry approved this very file; the files themselves lie outside the repository."""
import json
import sys
from pathlib import Path

import pytest
import yaml

from audio_ears.core import baselines
from audio_ears.suites.filters import judge_against_baseline

SOUND = {"rms": -23.1, "centroid": 165.0, "flatness": 0.3, "bands_db": [-8.0, -3.0, -6.0, -10.0]}
KEPT = {**SOUND, "engine_commit": "0123456789ab", "recorded": "2026-12-16"}
# As the registry is written: rules above the entries, and remarks between them.
WRITTEN = '''# The rules of the registry.
version: "1.0"

baselines:
  # Why the lead is the way it is.
  - patch_id: lead
    baseline_file: baselines/lead.json
    file_hash: "sha256:00"
    approved_by: "someone"
    compatibility:
      tests_catalog_version: "0.9"

# The schema of an entry.
'''


@pytest.fixture
def bass(tmp_path, monkeypatch):
    """A recorded baseline, and a registry that knows only another one."""
    monkeypatch.setattr(baselines, "REGISTRY", tmp_path / "registry.yaml")
    baselines.REGISTRY.write_text(WRITTEN)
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
    assert baselines.REGISTRY.read_text().startswith(WRITTEN)  # not a line of it is lost, the remarks neither
    known = entries()
    assert sorted(known) == ["baselines/bass.json", "baselines/lead.json"]
    entry = known["baselines/bass.json"]
    assert (entry["suite"], entry["engine_commit"], entry["recorded"], entry["approved_by"], entry["file_hash"]) == (
        "taste", "ba9876543210", "2026-12-16", "the second time", baselines.checksum(bass))


def test_what_is_approved_keeps_what_it_was_approved_by(bass):
    baselines.approve([bass], "measured twice")
    written = baselines.REGISTRY.read_text()
    assert baselines.approve([bass], "another reason") == [] and baselines.REGISTRY.read_text() == written


def test_an_entry_goes_stale_with_the_catalogs_it_was_measured_by(bass):
    from audio_ears.core import catalog
    baselines.approve([bass], "a test")
    registry = {"baselines": [entries()["baselines/bass.json"]]}
    tests, metrics = ({"version": baselines._version(name)} for name in ("tests_catalog", "metrics_catalog"))
    assert catalog._validate_baselines(registry, tests, {}, metrics) == []
    assert len(catalog._validate_baselines(registry, {"version": "9"}, {}, {"version": "9"})) == 2


def test_a_file_has_one_name_from_wherever_it_is_given(bass, monkeypatch):
    monkeypatch.chdir(bass.parent)
    assert baselines.approve([Path("bass.json")], "a test") == ["baselines/bass.json"]


def test_a_registry_written_another_way_is_left_alone(bass):
    baselines.REGISTRY.write_text(yaml.safe_dump(yaml.safe_load(WRITTEN)))
    written = baselines.REGISTRY.read_text()
    with pytest.raises(ValueError, match="nothing was entered"):
        baselines.approve([bass], "a test")
    assert baselines.REGISTRY.read_text() == written


@pytest.mark.parametrize("nothing", ["baselines: []", "baselines: []  # none yet", "baselines:"])
def test_a_registry_without_an_entry_takes_the_first_one(bass, nothing):
    baselines.REGISTRY.write_text(f'# The rules.\nversion: "1.0"\n\n{nothing}\n\n# The schema of an entry.\n')
    assert baselines.unapproved(bass) == "baselines/bass.json is not in the registry of baselines"
    assert baselines.approve([bass], "a test") == ["baselines/bass.json"]
    assert list(entries()) == ["baselines/bass.json"] and baselines.unapproved(bass) is None
    assert [line for line in baselines.REGISTRY.read_text().splitlines() if line.startswith("#")] == ["# The rules.", "# The schema of an entry."]


def test_the_registry_of_this_repository_takes_an_entry_and_loses_no_line(bass, monkeypatch):
    real = (baselines.DATA / "baseline_registry.yaml").read_text()
    baselines.REGISTRY.write_text(real)
    baselines.approve([bass], "a test")  # in the place of the one that stands there under this name
    after = baselines.REGISTRY.read_text()
    remarks = [line for line in real.splitlines() if line.lstrip().startswith("#")]
    assert len(remarks) > 30 and [line for line in after.splitlines() if line.lstrip().startswith("#")] == remarks
    was = {e["baseline_file"]: e for e in yaml.safe_load(real)["baselines"]}
    assert {n: e for n, e in entries().items() if n != "baselines/bass.json"} == {n: e for n, e in was.items() if n != "baselines/bass.json"}


def test_one_reason_does_not_stand_for_the_recordings_of_two_engines(bass, monkeypatch):
    other = bass.with_name("pad.json")
    other.write_text(json.dumps({**KEPT, "engine_commit": "ba9876543210"}))
    monkeypatch.setattr(baselines, "FOLDER", bass.parent)
    monkeypatch.setattr(sys, "argv", ["baselines", "--approve", "measured twice"])
    with pytest.raises(SystemExit, match="0123456789ab, ba9876543210"):
        baselines.main()
    assert sorted(entries()) == ["baselines/lead.json"]
    baselines.approve([bass], "the first engine")
    baselines.main()  # the other alone waits now
    assert {n: e["approved_by"] for n, e in entries().items()} == {
        "baselines/lead.json": "someone", "baselines/bass.json": "the first engine", "baselines/pad.json": "measured twice"}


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
