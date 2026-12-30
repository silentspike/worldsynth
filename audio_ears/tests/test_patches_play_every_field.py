"""Every field of the golden pack is played: each one, changed, changes what
the engine is sent. `voices` and `glide_to_next` stood in the pack for months
and nothing sent them."""
import copy
import re
from pathlib import Path

import pytest
import yaml

from audio_ears.core import patch_engine
from audio_ears.core.patch_engine import apply_patch, apply_variant, load_pack, timed_notes, unplayed_fields
from audio_ears.suites import golden_runner

PACK = load_pack()
VARIANTS = list(PACK["render_variants"])

# The parameter each field of a patch is, by its name in the engine. `osc#` is
# the oscillator's own number.
IS = {
    ("oscillators", "engine"): "osc#_engine", ("oscillators", "level"): "osc#_level",
    ("oscillators", "detune"): "osc#_detune", ("oscillators", "octave"): "osc#_octave",
    ("unison", "count"): "osc#_uni_count", ("unison", "detune"): "osc#_uni_detune",
    ("unison", "spread"): "osc#_uni_spread", ("unison", "blend"): "osc#_uni_blend",
    ("sub", "level"): "sub_level", ("sub", "shape"): "sub_shape", ("sub", "octave"): "sub_octave",
    ("noise", "level"): "osc3_level",
    ("filter", "type"): "filter_type", ("filter", "cutoff"): "filter_cutoff", ("filter", "resonance"): "filter_resonance",
    ("filter", "drive"): "filter_drive", ("filter", "morph"): "filter_morph",
    **{("amp_env", f): f"env_{f}" for f in ("attack", "decay", "sustain", "release")},
    **{("filter_env", f): f"fenv_{f}" for f in ("amount", "attack", "decay", "sustain", "release")},
    **{("chorus", f): f"fx_chorus_{f}" for f in ("mix", "rate", "depth")},
    ("output", "trim_db"): "master_volume",
}


def engine_numbers():
    """The parameters of the engine by name, from its own list."""
    text = (Path(__file__).resolve().parents[2] / "src/engine/param.zig").read_text()
    body = text[text.index("pub const ParamID = enum"):]
    return {name: int(number) for name, number in re.findall(r"^    (\w+) = (\d+),", body[:body.index("\n};")], re.M)}


NUMBERS = engine_numbers()


class Sent:
    """What a take sends of its sound."""
    def __init__(self):
        self.params = []

    def set_param(self, param_id, value):
        self.params.append((param_id, value))


@pytest.fixture(autouse=True)
def no_waiting(monkeypatch):
    monkeypatch.setattr(patch_engine.time, "sleep", lambda _s: None)


def sent(patch, variant, pack=PACK):
    to = Sent()
    apply_patch(to, patch)
    apply_variant(to, pack["render_variants"][variant], pack, patch)
    return to.params


def leaves(node, path=()):
    if isinstance(node, dict):
        for key, value in node.items():
            yield from leaves(value, (*path, key))
    elif isinstance(node, list):
        for i, value in enumerate(node):
            yield from leaves(value, (*path, i))
    else:
        yield path, node


def with_other(tree, path):
    """`tree` with another value at `path`, one that is allowed there."""
    tree = copy.deepcopy(tree)
    at = tree
    for step in path[:-1]:
        at = at[step]
    old = at[path[-1]]
    if path[-1] == "type":
        at[path[-1]] = "Comb" if old != "Comb" else "SVF"
    elif isinstance(old, bool):
        at[path[-1]] = not old
    else:
        # Oscillator 3 carries the noise; every other number takes one more.
        at[path[-1]] = 3 - old if path[-1] == "id" else old + 1
    return tree


@pytest.mark.parametrize("variant", VARIANTS)
@pytest.mark.parametrize("patch", PACK["patches"], ids=lambda p: p["id"])
def test_every_field_of_a_patch_reaches_the_engine(patch, variant):
    before = sent(patch, variant)
    fields = list(leaves(patch["synth"]))
    assert len(fields) >= 15
    silent = [path for path, _ in fields if sent({**patch, "synth": with_other(patch["synth"], path)}, variant) == before]
    assert silent == []


@pytest.mark.parametrize("patch", PACK["patches"], ids=lambda p: p["id"])
def test_every_field_of_a_patch_is_the_parameter_of_its_name(patch):
    """That something changes does not say it is the right thing: attack and decay could be swapped."""
    before = dict(sent(patch, "dry"))
    for path, _ in leaves(patch["synth"]):
        part, field = [p for p in ("synth", *path) if not isinstance(p, int)][-2:]
        if field in ("id", "voices"):  # which oscillator; several parameters (the test of one voice)
            continue
        number = patch["synth"]["oscillators"][path[1]]["id"] if path[0] == "oscillators" else ""
        want = {IS[part, field].replace("#", str(number))}
        if part == "noise" and not patch["synth"]["noise"]["level"]:
            want.add("osc3_engine")  # it comes on
        after = dict(sent({**patch, "synth": with_other(patch["synth"], path)}, "dry"))
        changed = {k for k in before.keys() | after.keys() if before.get(k) != after.get(k)}
        assert changed == {NUMBERS[name] for name in want}, path


def test_the_voice_parameters_are_the_ones_of_their_names():
    assert (patch_engine.VOICE_MODE, patch_engine.GLIDE_TIME, patch_engine.GLIDE_LEGATO, patch_engine.VOICE_LIMIT) == tuple(
        NUMBERS[name] for name in ("voice_mode", "glide_time", "glide_legato", "voice_limit"))


@pytest.mark.parametrize("name", list(PACK["midi_patterns"]))
def test_every_field_of_a_note_is_played(name):
    pattern = PACK["midi_patterns"][name]

    def played(notes):
        try:
            return timed_notes({**pattern, "notes": notes}, 0.5)
        except ValueError as error:  # moved to the end, it slides into nothing
            return str(error)
    before = played(pattern["notes"])
    assert isinstance(before, list)
    silent = [path for path, _ in leaves(pattern["notes"]) if played(with_other(pattern["notes"], path)) == before]
    # The length of a note that slides is where the next one begins.
    slides = {i for i, note in enumerate(pattern["notes"]) if note.get("glide_to_next")}
    assert [p for p in silent if not (p[1] == "length_beats" and p[0] in slides)] == []


@pytest.mark.parametrize("where", [
    ("oversampling",), ("patches", 0, "analysis_window_start_ms"), ("patches", 0, "synth", "portamento"),
    ("patches", 0, "synth", "filter", "keytrack"), ("patches", 0, "synth", "oscillators", 0, "warp"),
    ("patches", 0, "synth", "oscillators", 0, "unison", "phase"), ("patches", 0, "synth", "fx", "reverb"),
    ("patches", 0, "synth", "fx", "chorus", "voices"), ("midi_patterns", "bass_line", "swing"),
    ("midi_patterns", "bass_line", "notes", 0, "accent"), ("patches", 0, "synth", "sub", "drive"),
    ("macros", "motion", "curve"), ("macros", "character", "per_filter_targets", "Moog"),
    ("macros", "motion", "targets", 0, "scale"), ("render_variants", "slow_mod", "tempo"),
    ("render_variants", "slow_mod", "macro_states", "motoin"),
], ids=lambda w: str(w[-1]))
def test_a_field_nothing_plays_is_an_error_and_named(where, tmp_path):
    pack = copy.deepcopy(PACK)
    at = pack
    for step in where[:-1]:
        at = at[step]
    at[where[-1]] = [] if where[-1] == "Moog" else 1
    assert [f.rsplit(".", 1)[-1] for f in unplayed_fields(pack)] == [where[-1]]
    path = tmp_path / "pack.yaml"
    path.write_text(yaml.safe_dump(pack))
    with pytest.raises(ValueError, match=where[-1]):
        load_pack(path)


@pytest.mark.parametrize("target", [{"amount": 1.0}, {"param_id": 33}, {"param_id": 33, "amount": 1.0, "value": 1}], ids=str)
def test_a_macro_target_that_says_too_little_or_too_much_is_an_error(target):
    pack = copy.deepcopy(PACK)
    pack["macros"]["motion"]["targets"][0] = target
    assert unplayed_fields(pack) == [f"macros.motion.targets[0] {target}"]


def test_a_filter_the_engine_does_not_have_is_an_error_and_not_the_first_one():
    pack = copy.deepcopy(PACK)
    pack["patches"][0]["synth"]["filter"]["type"] = "Moog"
    assert unplayed_fields(pack) == [f"{pack['patches'][0]['id']}.synth.filter.type Moog"]


def test_one_voice_is_tied_and_slides_and_more_are_a_limit():
    for patch in PACK["patches"]:
        params = dict(sent(patch, "dry"))
        voices = patch["synth"]["voices"]
        if voices == 1:
            assert (params[287], params[290], params[289]) == (2, 1, 0.05) and 391 not in params, patch["id"]
        else:
            assert params[391] == voices and 287 not in params and 289 not in params, patch["id"]


def test_a_note_that_slides_is_held_into_the_next_and_the_others_end_as_written():
    acid = PACK["midi_patterns"]["acid_sequence"]
    notes = timed_notes(acid, golden_runner.BEAT_S)
    slides = [i for i, n in enumerate(acid["notes"]) if n.get("glide_to_next")]
    assert len(slides) == 2
    for i, (note, after) in enumerate(zip(notes, notes[1:])):
        if i in slides:
            assert note["end"] == after["start"] < note["off"] < after["end"] and after["slid"]
        else:
            assert note["off"] == note["end"] <= after["start"] and not after["slid"]
    # What is measured of a note does not run into the next one.
    spans = golden_runner.note_spans(acid)
    assert all(end <= start for (_, end, _), (start, _, _) in zip(spans, spans[1:]))


def test_the_last_note_cannot_slide():
    with pytest.raises(ValueError, match="slides into nothing"):
        timed_notes({"id": "one", "notes": [{"bar": 1, "beat": 1, "note": 60, "length_beats": 1, "glide_to_next": True}]}, 0.5)
