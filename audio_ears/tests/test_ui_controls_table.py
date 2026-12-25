"""The table of the window's controls: how it is made, and that what the suites name by hand agrees with it."""
import importlib.util
import re
from pathlib import Path

import pytest

from audio_ears.core.engine_defaults import engine_defaults
from audio_ears.core.fixtures import load_fixture
from audio_ears.core.transport import LAYER_STRIDE

ROOT = Path(__file__).resolve().parents[2]


@pytest.fixture(scope="module")
def made():
    spec = importlib.util.spec_from_file_location("ui_controls_table", ROOT / "scripts" / "ui-controls-table.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def control(testid, params, kind, via=(), **more):
    return {"testid": testid, "params": params, "kind": kind, "via": list(via), **more}


def test_each_parameter_gets_the_control_to_work_it_by(made):
    table = made.table([
        control("canvas-xy", [31, 32], "surface"),
        control("knob-cutoff", [31], "value"),
        control("select-type", [30], "select", options=[
            {"text": "S&H", "sets": [4], "disabled": False}, {"text": "Random", "sets": [4], "disabled": False},
            {"text": "Neural", "sets": [14], "disabled": True}]),
        control("radio-sub-1", [194], "choice", sets=[1]), control("radio-sub-0", [194], "choice", sets=[0]),
        control("btn-power", [28], "toggle", sets=[0], off=[1]),
        control("btn-link", [84], "toggle", sets=["on"], off=[0]),
        control("knob-rate", [56], "value", ["tab-lfo-lfo", "radio-lfo-2"]),
        control("knob-ratio", [175], "value", ["select-osc-1-engine=FM"]),
        control("knob-noise", [191], "value", ["tab-filter-2", "select-wave=Noise"]),
        control("field-mseg-time", [325], "value", ["btn-mseg-tab-2"]),
        control("btn-init", [], "button"), control("knob-layer-b", [1031], "value"),
    ])
    assert table == {
        "28": {"testid": "btn-power", "kind": "toggle", "on": 0, "off": 1},
        "30": {"testid": "select-type", "kind": "select", "choices": {"4": "S&H"}},
        "31": {"testid": "knob-cutoff", "kind": "knob"},
        "32": {"testid": "canvas-xy", "kind": "surface"},
        "56": {"testid": "knob-rate", "kind": "knob", "via": ["tab-lfo-lfo", "radio-lfo-2"]},
        "84": {"testid": "btn-link", "kind": "surface"},
        "175": {"testid": "knob-ratio", "kind": "knob", "with": "select-osc-1-engine=FM"},
        "191": {"testid": "knob-noise", "kind": "knob", "via": ["tab-filter-2"], "with": "select-wave=Noise"},
        "194": {"testid": "radio-sub-0", "kind": "choice", "choices": {"0": "radio-sub-0", "1": "radio-sub-1"}},
        "325": {"testid": "field-mseg-time", "kind": "knob", "via": ["btn-mseg-tab-2"]},
    }


def test_the_button_that_takes_one_away_stands_beside_its_row(made, monkeypatch):
    monkeypatch.setattr(made, "engine_defaults", lambda: {218: 2.0, 194: 0.0})
    table = made.table([
        control("btn-key-3", [218], "choice", sets=[3]), control("btn-key-4", [218], "choice", sets=[4]),
        control("btn-key-less", [218], "set", sets=[1]), control("btn-other", [218], "set", sets=[4]),
        control("radio-sub-0", [194], "choice", sets=[0]),
    ])
    assert table["218"] == {"testid": "btn-key-3", "kind": "choice", "choices": {"3": "btn-key-3", "4": "btn-key-4"}, "less": "btn-key-less"}
    assert "less" not in table["194"]


def test_the_cells_of_the_matrix_stand_for_every_slot(made):
    table = made.table([
        control("btn-lfo-dest-cut", [220, 221, 222], "surface"),
        control("cell-mod-lfo-1-cutoff", [220, 221, 222], "route", sets=[0, 0, 0.5]),
        control("cell-mod-mseg-1-pitch", [220, 221, 222], "route", sets=[19, 2, 0.5]),
        control("knob-rate", [50], "value"),
    ])
    assert list(table) == ["50", *map(str, range(220, 244))]
    assert table["220"]["cells"] == {"0 0": "cell-mod-lfo-1-cutoff", "19 2": "cell-mod-mseg-1-pitch"}
    assert table["243"] == {"testid": "cell-mod-lfo-1-cutoff", "kind": "route", "via": ["tab-lfo-matrix"]}


def test_the_walk_finds_what_a_choice_moves_without_a_word(made):
    link = control("btn-link", [84], "toggle", moves=[86])
    before = {84: 0.0, 85: 250.0, 86: 250.0}
    assert made.unsaid(link, before, {84: 1.0, 85: 250.0, 86: 375.0}) == []
    assert made.unsaid(link, before, {84: 1.0, 85: 375.0, 86: 375.0}) == [85]
    assert made.unsaid(control("btn-link", [84], "toggle"), before, {84: 1.0, 85: 250.0, 86: 375.0}) == [86]
    assert made.unsaid(control("btn-morph", [84], "toggle", leads=[86]), before, {84: 1.0, 85: 250.0, 86: 375.0}) == []


def test_the_table_keeps_what_a_control_moves_and_what_it_leads(made):
    table = made.table([control("btn-link", [84], "toggle", sets=[1], off=[0], moves=[86]), control("field-x", [210], "value", leads=[11, 10])])
    assert table["84"]["moves"] == [86] and "leads" not in table["84"]
    assert table["210"]["leads"] == [11, 10] and "moves" not in table["210"]


def test_the_morph_leads_what_a_scene_holds():
    """By the engine's own lists (scenes.zig): one more in a scene, and the window's controls have to say so."""
    scenes = (ROOT / "src" / "engine" / "scenes.zig").read_text()
    names = [name for ids in ("CONTINUOUS_IDS", "DISCRETE_IDS")
             for name in re.findall(r"\.(\w+)", re.search(rf"^pub const {ids} = \[_\]param\.ParamID\{{(.*?)^\}};", scenes, re.M | re.S).group(1))]
    numbers = {name: int(number) for name, number in re.findall(r"^    (\w+) = (\d+),", (ROOT / "src" / "engine" / "param.zig").read_text(), re.M)}
    window = load_fixture("worldsynth")["ui_window"]
    assert len(names) > 50
    for number in (210, 211, 212):
        assert window[number]["leads"] == [numbers[name] for name in names], window[number]["testid"]


class Window:
    """A window of one tab a row and one drawer with a switch in it; `drawer_open`: as a test before left it."""

    TABS = ("tab-filter-1", "tab-env-amp", "tab-lfo-lfo", "radio-lfo-1", "btn-mseg-tab-1", "radio-eq-band-1", "btn-header-keys", "btn-header-osc-view")

    def __init__(self, drawer_open):
        self.drawer_open = drawer_open
        self.did = []

    def init(self):
        self.did.append("INIT")  # the sound, not the drawers

    def controls(self):
        self.did.append("look")
        def entry(testid, params=(), kind="button", **more):
            return control(testid, list(params), kind, disabled=False, **more)
        inside = [entry("input-play-a", [380], "toggle", sets=[1], off=[0])] if self.drawer_open else []
        return [*(entry(tab, pressed=True) for tab in self.TABS), entry("btn-header-input", pressed=self.drawer_open),
                entry("knob-cutoff", [31], "value"), *inside]

    def click(self, testid, instant=False):
        if testid == "btn-header-input":
            self.drawer_open = not self.drawer_open
        elif testid == "input-play-a":
            assert self.drawer_open, "Element not found: input-play-a"


@pytest.mark.parametrize("drawer_open", [False, True])
def test_the_walk_is_the_same_with_a_drawer_left_open(made, monkeypatch, drawer_open):
    monkeypatch.setattr(made.time, "sleep", lambda seconds: None)
    window = Window(drawer_open)
    found = {entry["testid"]: entry["via"] for entry in made.walk(window, read=dict)}
    assert window.did[:2] == ["INIT", "look"]  # what a sound left by a test before brings is no part of the window
    assert found["input-play-a"] == ["btn-header-input"]
    assert found["knob-cutoff"] == []
    assert not window.drawer_open


def test_the_engine_is_asked_again_when_it_does_not_answer(made):
    asked = []

    def read(silent: int) -> dict:
        asked.append(1)
        if len(asked) <= silent:
            raise TimeoutError("the engine did not answer")
        return {1: 0.5}

    assert made.engine_values(lambda: read(3)) == {1: 0.5} and len(asked) == 4
    asked.clear()
    with pytest.raises(TimeoutError):
        made.engine_values(lambda: read(4))


def test_every_parameter_has_a_control_or_a_reason_for_none():
    fixture = load_fixture("worldsynth")
    bars = fixture["ui_bars"]
    window, without = set(fixture["ui_window"]), set(fixture["ui_without_control"])
    window |= set(range(bars["first"], bars["first"] + bars["keys"] * bars["of_a_key"]))
    engine = {number for number in engine_defaults() if number < LAYER_STRIDE}
    assert sorted(engine - window - without) == []
    assert sorted(window & without) == [] and sorted(without - engine) == []


def test_the_engines_said_to_hide_a_control_are_those_the_window_hides_it_for():
    # One too many, and a control that is missing there would go unseen: the suites would set it under another engine.
    page = (ROOT / "ui/src/lib/components/OscSection.svelte").read_text()
    names = re.findall(r"'([^']+)'", re.search(r"const ENGINES = \[(.*?)\]", page, re.S)[1])
    values = [int(value) for value in re.search(r"const ENGINE_PARAM_MAP = \[(.*?)\]", page)[1].split(",")]
    number = dict(zip(names, values, strict=True))
    own = {number[name] for name in re.findall(r"'([^']+)'", re.search(r"const OWN_SOUND = new Set<string>\(\[(.*?)\]\)", page)[1])}
    noise = re.findall(r"'([^']+)'", re.search(r"const WAVEFORMS = \[(.*?)\]", page)[1]).index("Noise")

    def rule(name):
        return re.search(rf"function {name}\(i: number\): boolean \{{\s*return (.*?);", page)[1]

    assert rule("takesWarps") == "!OWN_SOUND.has(oscEngines[i]) && oscEngines[i] !== 'Phase Distortion'"
    assert rule("takesUnison") == "!OWN_SOUND.has(oscEngines[i]) && !(oscEngines[i] === 'Subtractive' && oscWaveforms[i] === 'Noise')"
    # What stands around a control in the page: the nearest of these conditions before it.
    around = re.compile(r"\{#if (takesWarps\(i\)|takesUnison\(i\)|oscEngines\[i\] !== 'FM')\}")
    assert around.findall(page[:page.index("-uni-curve")])[-1] == "takesUnison(i)"
    assert around.findall(page[:page.index('displayLabel="Voices"')])[-1] == "takesUnison(i)"
    # The warps' own part ends before the cross modulation.
    assert page.count("{#if oscEngines[i] !== 'FM'}") == 2 and "{#if oscEngines[i] !== 'FM'}" in page[:page.index("-xmod-mode")]
    hidden = {"-warp-": own | {number["Phase Distortion"]}, "-uni": own | {noise}, "-xmod-": {number["FM"]}}

    fixture = load_fixture("worldsynth")
    window = {param: entry["testid"] for param, entry in fixture["ui_window"].items()}
    window |= {param: entry["testid"] for param, entry in fixture["ui_selects"].items()}
    for osc, engine in enumerate((10, 15, 20), start=1):
        due = {}
        for part, engines in hidden.items():
            params = {param for param, testid in window.items() if f"-osc-{osc}{part}" in testid}
            if params:
                due[frozenset(params)] = engines
        said = {frozenset(entry["hides"]): set(entry["engines"]) for entry in fixture["ui_hidden_by_engine"][engine]}
        assert said == due, f"oscillator {osc}"
    assert set(fixture["ui_hidden_by_engine"]) == {10, 15, 20, 30}


def test_the_filter_types_said_to_hide_a_control_are_those_the_window_hides_it_for():
    page = (ROOT / "ui/src/lib/components/FilterSection.svelte").read_text()
    fixture = load_fixture("worldsynth")
    types = re.findall(r"'(\w+)'", page.split("const FILTER_TYPES = [")[1].split("]")[0])
    assert types == fixture["ui_selects"][30]["values"]
    shown = {name: set(re.findall(r"filterType === '(\w+)'", page.split(f"let {name} = $derived(view.filter === 1 && ")[1].split(";")[0]))
             for name in ("isSvf", "usesMorph")}
    # What stands around a control in the page: the last of these conditions before it.
    around = re.compile(r"\{#if (\w+)[^}]*\}")
    assert around.findall(page[:page.index("-submode")])[-1] == "isSvf" and around.findall(page[:page.index('label="Filter Morph"')])[-1] == "usesMorph"
    number = {testid: param for param, testid in ((param, entry["testid"]) for param, entry in fixture["ui_window"].items())}
    due = {number["select-filter-1-submode"]: shown["isSvf"], number["knob-filter-morph"]: shown["usesMorph"]}
    said = {param: {types[n] for n in range(len(types)) if n not in entry["engines"]} for entry in fixture["ui_hidden_by_engine"][30] for param in entry["hides"]}
    assert said == due
    assert all(types[0] in names for names in shown.values())  # the way round goes by the first of them


def test_what_the_fixture_names_by_hand_is_what_the_window_has():
    fixture = load_fixture("worldsynth")
    window = fixture["ui_window"]
    assert len(window) > 200  # the window has that many at least, or the walk saw a part of it
    by_hand = {**fixture["ui_knobs"], **fixture["ui_step_cells"], **{number: entry["testid"] for table in ("ui_selects", "ui_points")
                                                                    for number, entry in fixture[table].items()}}
    assert {number: testid for number, testid in by_hand.items() if number not in window} == {}
    # The engine select stands beside the waveform select of the same parameter; a cell and a point are surfaces of their own.
    off = {number: (testid, window[number]["testid"]) for number, testid in fixture["ui_knobs"].items() if testid != window[number]["testid"]}
    assert off == {}


def test_the_fixture_names_each_choice_as_the_window_does():
    # A name the list does not have chooses nothing: the first entry of a warp reads "Warp 1", not "None".
    fixture = load_fixture("worldsynth")
    window = fixture["ui_window"]
    lists = {number: entry["values"] for number, entry in fixture["ui_selects"].items() if window[number]["kind"] == "select"}
    assert len(lists) >= 10
    off = {(number, value): (name, window[number]["choices"].get(str(value))) for number, names in lists.items()
           for value, name in enumerate(names) if name and name != window[number]["choices"].get(str(value))}
    assert off == {}


def test_the_routes_of_the_fm_matrix_take_a_value_in_the_window():
    window = load_fixture("worldsynth")["ui_window"]
    assert [window[number]["kind"] for number in range(181, 190)] == ["knob"] * 9
    page = (ROOT / "ui/src/lib/components/FmMatrix.svelte").read_text()
    assert "use:takesValue" in page and "data-step={0.01}" in page  # by these two the harness lists a control as one with a value
