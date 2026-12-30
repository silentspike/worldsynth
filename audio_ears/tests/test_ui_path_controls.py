"""On the UI path a value goes through its control and is read back from the engine."""
import json
import re
import time
from pathlib import Path

import pytest

from audio_ears.core import transport
from audio_ears.core.arrivals import Arrivals, behind, caught_up
from audio_ears.core.engine_defaults import engine_defaults, raw_ranges
from audio_ears.core.transport import REPEATS, TransportAdapter, run_until_valid
from audio_ears.core.ui_ledger import UiLedger
from audio_ears.tests.ui_desk import Desk

CUTOFF, RESO, OSC, SPAN, BYPASS, EQ, CELL, SUB, WARP = 31, 32, 10, 195, 28, 88, 300, 34, 140

FIXTURE = {
    "filter_cutoff": CUTOFF, "filter_resonance": RESO, "osc1_engine": OSC, "sub_level": SUB,
    "ui_knobs": {CUTOFF: "knob-cutoff", RESO: "knob-reso"},
    "ui_selects": {OSC: {"testid": "select-engine", "values": ["Subtractive", "", "", "", "", "", "FM", "Wavetable"]},
                   SPAN: {"testid": "select-tier", "values": ["Eco", "High", "Ultra"]}},
    "ui_waveform_selects": {OSC: {"testid": "select-wave", "values": ["Sine", "Saw", "Square", "Triangle", "Noise", "Supersaw"]}},
    "ui_points": {EQ: {"testid": "handle-eq", "rest": 0.0, "snap": 0.15, "range": [-12.0, 12.0]}},
    "ui_step_cells": {CELL: "cell-0"},
    "ui_panel": {BYPASS: {"testid": "btn-bypass", "kind": "toggle"}},
    "ui_without_control": {SUB: "the window has no control for it"},
}


def controls(**changed) -> dict:
    """The page, every control on its own parameter; `changed`: testid with _ for -, what is different about it."""
    page = {
        "knob-cutoff": {"param": CUTOFF, "kind": "knob", "min": 20.0, "max": 20000.0, "step": 0.0},
        "knob-reso": {"param": RESO, "kind": "knob", "min": 0.0, "max": 1.0, "step": 0.01},
        "select-engine": {"param": OSC, "kind": "select", "values": FIXTURE["ui_selects"][OSC]["values"]},
        "select-wave": {"param": OSC, "kind": "select", "values": FIXTURE["ui_waveform_selects"][OSC]["values"]},
        "select-tier": {"param": SPAN, "kind": "select", "values": ["Eco", "High", "Ultra"]},
        "btn-bypass": {"param": BYPASS, "kind": "toggle"},
        "handle-eq": {"param": EQ, "kind": "point", "unit": -6.0, "height": 12.0, "at_rest": 12.0},
        "cell-0": {"param": CELL, "kind": "step", "height": 50.0},
    }
    for name, change in changed.items():
        page[name.replace("_", "-")].update(change)
    return page


KINDS = [
    ("knob_cutoff", "filter_cutoff", 440.0), ("select_tier", SPAN, 2), ("btn_bypass", BYPASS, 1.0), ("handle_eq", EQ, 6.0),
    ("cell_0", CELL, 0.7), ("select_wave", "osc1_engine", 3)]


@pytest.fixture(autouse=True)
def quick(monkeypatch):
    monkeypatch.setattr(transport, "READ_BACK_S", 0.0)
    monkeypatch.setattr(transport, "UI_FOLLOWS_S", 0.01)


def rig(page=None, values=None):
    desk = Desk(controls() if page is None else page,
                {CUTOFF: 1000.0, RESO: 0.0, OSC: 1.0, SPAN: 1.0, BYPASS: 0.0, EQ: 0.0, CELL: 0.0, SUB: 0.0, **(values or {})})
    adapter = TransportAdapter(desk.send, client=desk, fixture=FIXTURE, read_layer=desk.read, arrivals=desk, defaults=lambda: desk.defaults,
                               machine=desk.machine)
    adapter.build_param_map()
    adapter._ui_layer = 0
    return adapter, desk


def raw_sets(desk) -> list:
    return [(number, value) for way, what, number, value in desk.log if (way, what) == ("raw", "set_param")]


# ── a value goes through its control, and nowhere else ────────────────

def test_a_value_goes_to_its_control_alone_and_the_test_gets_what_the_engine_holds():
    adapter, desk = rig()
    adapter.set_param("filter_resonance", 0.333)
    assert desk.log == []
    adapter.flush_ui()
    assert [entry[:3] for entry in desk.log] == [("ui", "set_param", RESO)]
    assert desk.engine[RESO] == pytest.approx(0.33)  # the knob goes in steps of 0.01
    assert adapter.held("filter_resonance") == desk.engine[RESO]
    assert adapter.ledger.errors == [] and adapter.ledger.counts() == (1, 0)
    assert "held off its value by the steps of its control: filter_resonance (32) 0.333 asked for, 0.33 held" in adapter.ledger.lines()


@pytest.mark.parametrize("testid, what, value", KINDS)
def test_every_kind_of_control_is_proved_and_nothing_goes_past_it(testid, what, value):
    adapter, desk = rig()
    adapter.set_param(what, value)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and adapter.ledger.counts() == (1, 0)
    assert raw_sets(desk) == []
    assert adapter.held(what) == pytest.approx(value, abs=0.09)


@pytest.mark.parametrize("testid, what, value", KINDS)
def test_every_kind_of_control_fails_when_wired_to_another_parameter(testid, what, value):
    adapter, desk = rig(controls(**{testid: {"param": 99}}))
    adapter.set_param(what, value)
    adapter.flush_ui()
    (error,) = adapter.ledger.errors
    assert testid.replace("_", "-") in error and "it moved parameter 99" in error
    assert adapter.ledger.counts() == (0, 0)
    assert raw_sets(desk) == []  # nothing puts it right past the control


def test_two_controls_that_are_exchanged_both_fail():
    page = controls(knob_cutoff={"param": RESO}, knob_reso={"param": CUTOFF})
    adapter, _desk = rig(page)
    adapter.set_params(filter_cutoff=440.0, filter_resonance=0.5)
    assert len(adapter.ledger.errors) == 2


@pytest.mark.parametrize("held", [0.2, 0.5])
def test_two_controls_that_are_exchanged_and_asked_for_the_same_both_fail(held):
    # Together they bring both values, each the other's; and where the engine holds them already, both go away alike.
    page = controls(knob_cutoff={"param": RESO, "min": 0.0, "max": 1.0}, knob_reso={"param": CUTOFF})
    adapter, _desk = rig(page, {CUTOFF: held, RESO: held})
    adapter.set_params(filter_cutoff=0.5, filter_resonance=0.5)
    assert len(adapter.ledger.errors) == 2 and adapter.ledger.counts() == (0, 0)


def test_a_control_that_moves_another_fails_though_the_other_is_put_right_after_it():
    adapter, desk = rig(controls(knob_cutoff={"brings": {RESO: 0.7}}))
    adapter.set_params(filter_cutoff=440.0, filter_resonance=0.5)
    assert desk.engine[CUTOFF] == 440.0 and desk.engine[RESO] == 0.5
    (error,) = adapter.ledger.errors
    assert error == "filter_resonance (32): moved from 0.0 to 0.7 by knob-cutoff"
    record(adapter, 0.0, "run_1")
    results = [{"name": "T", "objective_score": 10}]
    assert adapter.ledger.charge(results, {"T": ["a"]}, {"a": "run_1"}.get) == 1


def test_controls_that_proved_themselves_go_together():
    adapter, desk = rig()
    adapter.set_params(filter_cutoff=440.0, filter_resonance=0.5)
    desk.batches.clear()
    adapter.set_params(filter_cutoff=880.0, filter_resonance=0.3)
    assert [len(batch) for batch in desk.batches] == [2] and adapter.ledger.errors == []


def test_a_parameter_no_control_says_it_sets_fails_unless_it_is_known_to_have_none():
    # The knob of the cutoff names another parameter: the walk of the window finds none for the cutoff.
    adapter, desk = rig()
    adapter.fixture = {**FIXTURE, "ui_knobs": {RESO: "knob-reso"}}
    adapter._param_map_built, adapter._param_map = False, {}
    adapter.set_param("filter_cutoff", 440.0)
    (error,) = adapter.ledger.errors
    assert error.startswith("filter_cutoff (31): no control of the window says it sets it")


def test_a_value_the_engine_holds_already_is_brought_by_the_control_all_the_same():
    # 1000 Hz is what the engine starts at: reading 1000 back says nothing. The control has to leave it and come back.
    adapter, desk = rig(controls(knob_cutoff={"dead": True}))
    adapter.set_param("filter_cutoff", 1000.0)
    adapter.flush_ui()
    assert len(adapter.ledger.errors) == 1
    adapter, desk = rig()
    adapter.set_param("filter_cutoff", 1000.0)
    adapter.flush_ui()
    (away, back) = desk.log
    assert away[:3] == back[:3] == ("ui", "set_param", CUTOFF)
    assert abs(away[3] - 1000.0) > 100.0 and back[3] == desk.engine[CUTOFF] == 1000.0
    assert adapter.ledger.errors == []


FREEZE = 206


def stops(last, stands, **changed):
    """A knob that has only whole stops from 0 to `last`, as the one of the spectral freeze with its two."""
    page = {**controls(), "knob-spectral-freeze": {"param": FREEZE, "kind": "knob", "min": 0.0, "max": float(last), "step": 1.0, **changed}}
    adapter, desk = rig(page, {FREEZE: float(stands)})
    adapter.fixture = {**FIXTURE, "ui_window": {FREEZE: {"testid": "knob-spectral-freeze", "kind": "knob"}}}
    return adapter, desk


@pytest.mark.parametrize("last, stands, by", [(1, 0, 1), (1, 1, 0), (2, 1, 2), (2, 0, 2), (2, 2, 0)])
def test_a_knob_of_few_stops_is_proved_by_its_end_further_off(last, stands, by):
    adapter, desk = stops(last, stands)
    adapter.set_param(FREEZE, stands)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and adapter.ledger.counts() == (1, 0)
    assert desk.log == [("ui", "set_param", FREEZE, float(by)), ("ui", "set_param", FREEZE, float(stands))]


@pytest.mark.parametrize("wrong", [{"dead": True}, {"param": 99}])
@pytest.mark.parametrize("stands", [0, 1])
def test_a_knob_of_two_stops_that_does_nothing_or_moves_another_parameter_fails(wrong, stands):
    adapter, desk = stops(1, stands, **wrong)
    adapter.set_param(FREEZE, stands)
    adapter.flush_ui()
    (error,) = adapter.ledger.errors
    assert "knob-spectral-freeze" in error and "no other value" not in error
    assert adapter.ledger.counts() == (0, 0) and raw_sets(desk) == []


def test_a_knob_of_one_stop_has_nothing_to_prove_it_by():
    adapter, desk = stops(0, 0)
    adapter.set_param(FREEZE, 0)
    adapter.flush_ui()
    assert "no other value to prove it by" in adapter.ledger.errors[0]


def test_a_knob_that_ends_at_zero_is_not_asked_for_more():
    """A level from -60 to 0 dB that stands at -5.5: a tenth of its way up would be past its end."""
    adapter, desk = stops(0, -5.5, min=-60.0, step=0.1)
    adapter.set_param(FREEZE, -5.5)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and adapter.ledger.counts() == (1, 0)
    assert [value for *_, value in desk.log] == pytest.approx([-11.5, -5.5])


def test_a_switch_that_stands_right_is_turned_over_twice():
    adapter, desk = rig()
    adapter.set_param(BYPASS, 0.0)
    adapter.flush_ui()
    assert [entry[3] for entry in desk.log if entry[1] == "set_param"] == [1.0, 0.0]
    assert adapter.ledger.errors == []


def test_a_switch_that_shows_something_else_than_the_engine_holds_fails():
    adapter, desk = rig()
    shown = desk.control_state
    desk.control_state = lambda testids, valuetext=False, reach=False: {
        testid: {**state, "on": True} if state and "on" in state else state for testid, state in shown(testids, reach=reach).items()}
    adapter.set_param(BYPASS, 1.0)
    adapter.flush_ui()
    assert "does not show" in adapter.ledger.errors[0]


def test_a_control_that_moves_a_second_parameter_fails_though_its_own_is_right():
    adapter, _desk = rig(controls(knob_cutoff={"brings": {RESO: 0.7}}))
    adapter.set_param("filter_cutoff", 440.0)
    adapter.flush_ui()
    (error,) = adapter.ledger.errors
    assert error == "filter_resonance (32): moved from 0.0 to 0.7 by knob-cutoff"


def test_what_a_choice_brings_along_is_put_back_by_the_control_of_what_was_set(monkeypatch):
    monkeypatch.setitem(FIXTURE, "ui_window", {OSC: {"testid": "select-engine", "kind": "select", "moves": [RESO]}})
    adapter, desk = rig(controls(select_engine={"brings": {RESO: 0.0}}))
    adapter.set_params(filter_resonance=0.5)
    adapter.set_param("osc1_engine", 6)
    adapter.flush_ui()
    assert desk.engine[RESO] == 0.5 and desk.engine[OSC] == 6.0
    assert raw_sets(desk) == [] and adapter.ledger.errors == []


@pytest.mark.parametrize("set_before", [True, False])
def test_a_choice_that_brings_what_it_does_not_name_fails(set_before):
    # A value nobody set is the one that matters: it colours the recording and nothing puts it back.
    adapter, _desk = rig(controls(select_tier={"brings": {RESO: 0.7}}))
    if set_before:
        adapter.set_param("filter_resonance", 0.5)
    adapter.set_param(SPAN, 2)
    adapter.flush_ui()
    assert any("filter_resonance (32): moved from" in error and "by select-tier" in error for error in adapter.ledger.errors)


def test_a_knob_may_be_off_by_half_its_step_and_no_more():
    for off, errors in ((0.004, 0), (0.006, 1)):
        adapter, desk = rig()
        desk._apply = lambda command, desk=desk, off=off: desk._from_ui({"param": RESO}, 0.5 + off) or True
        adapter.set_param("filter_resonance", 0.5)
        adapter.flush_ui()
        assert len(adapter.ledger.errors) == errors, off


def test_a_choice_has_no_tolerance():
    adapter, desk = rig()
    desk._apply = lambda command: desk._from_ui({"param": SPAN}, 0.0) or True
    adapter.set_param(SPAN, 2)
    adapter.flush_ui()
    assert len(adapter.ledger.errors) == 1


def test_what_the_control_cannot_reach_is_named_and_the_test_gets_where_it_ends():
    adapter, desk = rig()
    adapter.set_param("filter_resonance", 1.2)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and raw_sets(desk) == []
    assert adapter.held("filter_resonance") == 1.0
    assert any(line.startswith("beyond the reach") and "1.2" in line for line in adapter.ledger.lines())


def test_a_control_that_is_not_in_the_page_is_a_failure():
    page = controls()
    del page["knob-cutoff"]
    adapter, desk = rig(page)
    adapter.set_param("filter_cutoff", 440.0)
    adapter.flush_ui()
    assert adapter.ledger.errors == ["filter_cutoff (31): knob-cutoff is not in the page"]
    assert raw_sets(desk) == []


def test_a_waveform_after_another_engine_goes_by_the_subtractive_engine():
    adapter, desk = rig(values={OSC: 7.0})
    adapter.set_param("osc1_engine", 1)
    adapter.flush_ui()
    chosen = [(command["testid"], command["value"]) for batch in desk.batches for command in batch]
    assert chosen[0] == ("select-engine", "Subtractive") and chosen[-1] == ("select-wave", "Saw")
    assert adapter.ledger.errors == [] and desk.engine[OSC] == 1.0


def warps(values):
    """The window leaves the warp out for the engine 7, and the engine keeps its value."""
    page = controls()
    page["select-warp"] = {"param": WARP, "kind": "select", "values": ["Off", "Bend", "PWM"], "shown": lambda engine: round(engine[OSC]) != 7}
    adapter, desk = rig(page, values={WARP: 0.0, **values})
    adapter.fixture = {**FIXTURE, "ui_selects": {**FIXTURE["ui_selects"], WARP: {"testid": "select-warp", "values": ["Off", "Bend", "PWM"]}},
                       "ui_hidden_by_engine": {OSC: [{"engines": [7], "hides": [WARP]}]}}
    return adapter, desk


def chosen(desk):
    return [(command["testid"], command["value"]) for batch in desk.batches for command in batch]


def test_what_an_engine_hides_is_set_before_it_is_chosen():
    adapter, desk = warps({OSC: 0.0})
    adapter.set_param("osc1_engine", 7)
    adapter.set_param(WARP, 2)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and desk.engine[OSC] == 7.0 and desk.engine[WARP] == 2.0
    assert chosen(desk) == [("select-warp", "PWM"), ("select-engine", "Wavetable")]


def test_what_the_engine_hides_already_is_set_by_another_and_the_engine_chosen_again():
    for also_asked in (False, True):
        adapter, desk = warps({OSC: 7.0})
        if also_asked:
            adapter.set_param("osc1_engine", 7)
        adapter.set_param(WARP, 2)
        adapter.flush_ui()
        assert adapter.ledger.errors == [] and desk.engine[OSC] == 7.0 and desk.engine[WARP] == 2.0
        assert chosen(desk)[0] == ("select-engine", "Subtractive") and chosen(desk)[-1] == ("select-engine", "Wavetable")


def test_a_control_that_no_engine_shows_is_still_an_error():
    for engine in (0.0, 7.0):
        adapter, desk = warps({OSC: engine})
        del desk.controls["select-warp"]
        adapter.set_param("osc1_engine", 7)
        adapter.set_param(WARP, 2)
        adapter.flush_ui()
        assert len(adapter.ledger.errors) == 1 and "select-warp is not in the page" in adapter.ledger.errors[0]
        assert desk.engine[WARP] == 0.0 and desk.engine[OSC] == 7.0


def test_a_hidden_value_that_stands_already_turns_no_engine():
    adapter, desk = warps({OSC: 7.0})
    adapter.set_param(WARP, 0)
    adapter.flush_ui()
    assert chosen(desk) == [] and adapter.ledger.errors == []
    assert any("left out by the choice of select-engine" in line for line in adapter.ledger.lines())


def test_a_value_that_stands_is_proved_before_its_control_is_hidden():
    adapter, desk = warps({OSC: 0.0})
    adapter.set_param("osc1_engine", 7)
    adapter.set_param(WARP, 0)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and desk.engine[OSC] == 7.0 and desk.engine[WARP] == 0.0
    assert [testid for testid, _value in chosen(desk)] == ["select-warp", "select-warp", "select-engine"]


def test_what_the_choice_on_the_way_moves_beside_the_engine_is_a_failure_and_comes_back():
    adapter, desk = warps({OSC: 7.0, RESO: 0.0})
    adapter.set_param("filter_resonance", 0.2)
    adapter.flush_ui()
    work = desk._from_ui

    def leaks(control, value, *rest, **more):
        result = work(control, value, *rest, **more)
        if control.get("param") == OSC and desk.engine[OSC] == 0.0:
            desk.engine[RESO] = 0.9
        return result

    desk._from_ui = leaks
    adapter.set_param(WARP, 2)
    adapter.flush_ui()
    assert len(adapter.ledger.errors) == 1 and "moved from 0.2 to 0.9 by select-engine" in adapter.ledger.errors[0]
    assert desk.engine[RESO] == 0.2 and desk.engine[WARP] == 2.0 and desk.engine[OSC] == 7.0


UNISON = 155


def unison(values, last_wave=1):
    """The window leaves the warp out for the engine 7, the unison for it and for the noise (4) of the subtractive one,
    which comes back with the waveform it had last."""
    adapter, desk = warps({UNISON: 1.0, **values})
    desk.controls["knob-unison"] = {"param": UNISON, "kind": "knob", "min": 1.0, "max": 16.0, "step": 1.0, "shown": lambda engine: round(engine[OSC]) not in (4, 7)}
    adapter.fixture = {**adapter.fixture, "ui_window": {UNISON: {"testid": "knob-unison", "kind": "knob"}},
                       "ui_hidden_by_engine": {OSC: [{"engines": [7], "hides": [WARP]}, {"engines": [4, 7], "hides": [UNISON]}]}}
    work = desk._from_ui
    desk._from_ui = lambda control, value: work(control, last_wave if control is desk.controls["select-engine"] and value == 0 else value)
    return adapter, desk


@pytest.mark.parametrize("held, asked, last_wave, engines", [
    (4.0, None, 4, [("select-wave", "Sine"), ("select-wave", "Noise")]),
    (4.0, 4, 4, [("select-wave", "Sine"), ("select-wave", "Noise")]),
    (1.0, 4, 1, [("select-wave", "Noise")]),
    (7.0, None, 1, [("select-engine", "Subtractive"), ("select-engine", "Wavetable")]),
    (7.0, None, 4, [("select-engine", "Subtractive"), ("select-wave", "Sine"), ("select-engine", "Wavetable")]),
    (4.0, 7, 4, [("select-wave", "Sine"), ("select-engine", "Wavetable")]),
])
def test_what_noise_hides_is_set_by_another_waveform_and_the_noise_chosen_again(held, asked, last_wave, engines):
    adapter, desk = unison({OSC: held}, last_wave)
    if asked is not None:
        adapter.set_param("osc1_engine", asked)
    adapter.set_param(UNISON, 5)
    adapter.flush_ui()
    assert adapter.ledger.errors == []
    assert desk.engine[UNISON] == 5.0 and desk.engine[OSC] == (held if asked is None else asked)
    turned = [one for one in chosen(desk) if one[0] != "knob-unison"]
    assert turned[:1] == engines[:1] and turned[-1] == engines[-1] and [one for one in turned if one in engines] == engines


def test_the_warp_and_the_unison_are_set_on_one_way_round():
    adapter, desk = unison({OSC: 7.0}, last_wave=4)
    adapter.set_param(WARP, 2)
    adapter.set_param(UNISON, 5)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and (desk.engine[WARP], desk.engine[UNISON], desk.engine[OSC]) == (2.0, 5.0, 7.0)
    assert chosen(desk).count(("select-engine", "Subtractive")) == 1 and chosen(desk)[-1] == ("select-engine", "Wavetable")


def test_a_unison_that_no_engine_shows_is_still_an_error_and_the_noise_comes_back():
    adapter, desk = unison({OSC: 4.0}, last_wave=4)
    del desk.controls["knob-unison"]
    adapter.set_param(UNISON, 5)
    adapter.flush_ui()
    assert len(adapter.ledger.errors) == 1 and "knob-unison is not in the page" in adapter.ledger.errors[0]
    assert desk.engine[UNISON] == 1.0 and desk.engine[OSC] == 4.0


LEVEL = 178


def operators(values, shown_for=6):
    """The window shows the level of an operator for one engine, FM."""
    page = controls()
    page["knob-level"] = {"param": LEVEL, "kind": "knob", "min": 0.0, "max": 1.0, "step": 0.01, "shown": lambda engine: round(engine[OSC]) == shown_for}
    adapter, desk = rig(page, values={LEVEL: 1.0, **values})
    adapter.fixture = {**FIXTURE, "ui_hidden_by_engine": {OSC: [{"engines": [], "hides": []}]},
                       "ui_window": {LEVEL: {"testid": "knob-level", "kind": "knob", "with": "select-engine=FM"}}}
    return adapter, desk


@pytest.mark.parametrize("held, asked, last", [(1.0, None, ("select-wave", "Saw")), (1.0, 0, ("select-wave", "Sine")), (1.0, 7, ("select-engine", "Wavetable")),
                                               (6.0, 1, ("select-wave", "Saw")), (6.0, 7, ("select-engine", "Wavetable")),
                                               (7.0, None, ("select-engine", "Wavetable"))])
def test_what_one_engine_shows_is_set_with_it_and_the_engine_asked_for_chosen_again(held, asked, last):
    adapter, desk = operators({OSC: held})
    if asked is not None:
        adapter.set_param("osc1_engine", asked)
    adapter.set_param(LEVEL, 0.25)
    adapter.flush_ui()
    assert adapter.ledger.errors == []
    assert desk.engine[LEVEL] == 0.25 and desk.engine[OSC] == (held if asked is None else asked)
    assert chosen(desk)[-1] == last and (held == 6.0 or ("select-engine", "FM") in chosen(desk))


def test_what_one_engine_shows_turns_no_engine_where_it_stands_already_or_plays():
    adapter, desk = operators({OSC: 1.0})
    adapter.set_param(LEVEL, 1.0)
    adapter.flush_ui()
    assert chosen(desk) == [] and adapter.ledger.errors == []
    adapter, desk = operators({OSC: 1.0})
    adapter.set_param("osc1_engine", 6)
    adapter.set_param(LEVEL, 0.25)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and desk.engine[LEVEL] == 0.25 and desk.engine[OSC] == 6.0
    assert [testid for testid, _value in chosen(desk)].count("select-engine") == 1


TYPE, MODE, MORPH = 30, 38, 39


@pytest.mark.parametrize("held, asked", [(0.0, 1), (1.0, None), (1.0, 4), (1.0, 0), (1.0, 2)])
def test_what_a_filter_type_hides_is_set_where_it_is_shown_behind_its_tab(held, asked):
    page = {**controls(), "select-type": {"param": TYPE, "kind": "select", "values": ["SVF", "Ladder", "Comb", "Formant", "Phaser"]},
            "select-mode": {"param": MODE, "kind": "select", "values": ["LP", "HP", "BP"], "shown": lambda engine: engine[TYPE] == 0},
            "knob-morph": {"param": MORPH, "kind": "knob", "min": 0.0, "max": 1.0, "step": 0.01, "shown": lambda engine: engine[TYPE] in (0, 2, 3)}}
    adapter, desk = rig(page, values={TYPE: held, MODE: 0.0, MORPH: 0.0})
    tab = {"via": ["tab-filter-1"]}
    adapter.fixture = {**FIXTURE, "ui_selects": {**FIXTURE["ui_selects"], TYPE: {"testid": "select-type", "values": page["select-type"]["values"]}},
                       "ui_hidden_by_engine": {TYPE: [{"engines": [1, 2, 3, 4], "hides": [MODE]}, {"engines": [1, 4], "hides": [MORPH]}]},
                       "ui_window": {TYPE: {"testid": "select-type", "kind": "select", "choices": {str(n): name for n, name in enumerate(page["select-type"]["values"])}, **tab},
                                     MODE: {"testid": "select-mode", "kind": "select", "choices": {"0": "LP", "1": "HP", "2": "BP"}, **tab},
                                     MORPH: {"testid": "knob-morph", "kind": "knob", **tab}}}
    for mode, morph in ((2, 0.4), (1, 0.7)):  # the second time each is proved, and they go together
        if asked is not None:
            adapter.set_param(TYPE, asked)
        adapter.set_param(MODE, mode)
        adapter.set_param(MORPH, morph)
        adapter.flush_ui()
        assert adapter.ledger.errors == []
        assert (desk.engine[TYPE], desk.engine[MODE], desk.engine[MORPH]) == pytest.approx((held if asked is None else asked, mode, morph))
    assert desk.clicks and set(desk.clicks) == {"tab-filter-1"}


COLOUR = 191


def noise(values):
    """The window shows the colour of the noise, a list, for one waveform."""
    page = controls()
    page["select-colour"] = {"param": COLOUR, "kind": "select", "values": ["White", "Pink", "Brown"], "shown": lambda engine: round(engine[OSC]) == 4}
    adapter, desk = rig(page, values={COLOUR: 0.0, **values})
    colours = {"testid": "select-colour", "kind": "select", "choices": {"0": "White", "1": "Pink", "2": "Brown"}, "with": "select-wave=Noise"}
    adapter.fixture = {**FIXTURE, "ui_hidden_by_engine": {OSC: [{"engines": [], "hides": []}]}, "ui_window": {COLOUR: colours}}
    return adapter, desk


@pytest.mark.parametrize("first", ["the colour", "the waveform"])
@pytest.mark.parametrize("held", [1.0, 7.0])
def test_a_list_that_another_list_brings_comes_after_it_also_once_both_are_proved(held, first):
    adapter, desk = noise({OSC: held})
    for colour, wave in ((1, 4), (2, 4), (0, 1), (1, 4)):
        both = [(COLOUR, colour), (OSC, wave)]
        for number, value in both if first == "the colour" else both[::-1]:
            adapter.set_param(number, value)
        adapter.flush_ui()
        assert adapter.ledger.errors == [] and (desk.engine[COLOUR], desk.engine[OSC]) == (colour, wave)


@pytest.mark.parametrize("held, asked, last", [(1.0, None, ("select-wave", "Saw")), (4.0, 1, ("select-wave", "Saw")), (4.0, 7, ("select-engine", "Wavetable")),
                                               (7.0, None, ("select-engine", "Wavetable"))])
def test_what_one_waveform_shows_is_set_with_it_and_what_is_to_play_chosen_after_it(held, asked, last):
    adapter, desk = noise({OSC: held, COLOUR: 2.0})
    if asked is not None:
        adapter.set_param(OSC, asked)
    adapter.set_param(COLOUR, 0)
    adapter.flush_ui()
    assert adapter.ledger.errors == []
    assert desk.engine[COLOUR] == 0.0 and desk.engine[OSC] == (held if asked is None else asked) and chosen(desk)[-1] == last


def test_what_no_engine_shows_is_still_an_error_and_the_engine_comes_back():
    adapter, desk = operators({OSC: 1.0}, shown_for=None)
    adapter.set_param(LEVEL, 0.25)
    adapter.flush_ui()
    assert len(adapter.ledger.errors) == 1 and "knob-level is not in the page" in adapter.ledger.errors[0]
    assert desk.engine[LEVEL] == 1.0 and desk.engine[OSC] == 1.0


def test_the_oscillator_suite_sets_the_operators_where_fm_plays_and_nowhere_else():
    from audio_ears.suites.osc_test_registry import RECORDINGS
    from audio_ears.suites.oscillators import played_engines
    fm = {name for name, spec in RECORDINGS.items() if 6 in played_engines(spec)}
    assert {"osc_engswitch_wt_fm", "osc_engswitch_fm_va"} <= fm
    assert all(name.startswith(("osc_fm_", "osc_engswitch_")) for name in fm), fm
    assert 7 in played_engines(RECORDINGS["osc_engswitch_va_wt"])


def test_a_parameter_of_another_layer_is_set_on_its_tab():
    adapter, desk = rig(values={1000 + CUTOFF: 1000.0})
    adapter.set_param(1000 + CUTOFF, 440.0)
    adapter.flush_ui()
    assert desk.clicks == ["radio-layer-b"]
    assert desk.engine[1000 + CUTOFF] == 440.0 and desk.engine[CUTOFF] == 1000.0
    assert adapter.ledger.errors == [] and adapter.ledger.counts() == (1, 0)


def test_a_value_a_suite_sends_itself_goes_by_the_control_too():
    adapter, desk = rig()
    adapter.ws_send(json.dumps({"cmd": "set_param", "id": CUTOFF, "val": 440.0}))
    adapter.flush_ui()
    assert raw_sets(desk) == [] and desk.engine[CUTOFF] == 440.0
    assert adapter.ledger.counts() == (1, 0)


def test_a_control_is_turned_away_once_a_run_and_read_back_after_that():
    adapter, desk = rig()
    adapter.set_param("filter_cutoff", 1000.0)
    adapter.flush_ui()
    assert len(desk.log) == 2  # away and back
    adapter.set_param("filter_cutoff", 1000.0)
    adapter.flush_ui()
    assert len(desk.log) == 2 and adapter.ledger.errors == [] and adapter.held("filter_cutoff") == 1000.0


def test_a_control_that_failed_has_proved_nothing():
    adapter, desk = rig(controls(knob_cutoff={"brings": {RESO: 0.7}}))
    adapter.set_param("filter_cutoff", 440.0)
    adapter.flush_ui()
    sent = len(desk.log)
    adapter.set_param("filter_cutoff", 440.0)
    adapter.flush_ui()
    assert len(desk.log) == sent + 2


def test_a_swapped_test_id_fails_without_the_map_being_built_first():
    # The table of the window knows the right knob; the one written by hand comes first and is wrong here.
    fixture = {**FIXTURE, "ui_knobs": {CUTOFF: "knob-reso"}, "ui_window": {CUTOFF: {"testid": "knob-cutoff", "kind": "knob"}}}
    desk = Desk(controls(), {CUTOFF: 1000.0, RESO: 0.0})
    adapter = TransportAdapter(desk.send, client=desk, fixture=fixture, read_layer=desk.read, arrivals=desk, defaults=lambda: desk.defaults,
                               machine=desk.machine)
    adapter._ui_layer = 0
    adapter.set_param("filter_cutoff", 0.5)
    adapter.flush_ui()
    assert any("filter_cutoff" in error for error in adapter.ledger.errors) and raw_sets(desk) == []


# ── INIT ─────────────────────────────────────────────────────────────

def test_init_goes_by_its_button_alone():
    adapter, desk = rig()
    adapter.reset()
    adapter.set_params(filter_cutoff=440.0)
    adapter.reset()
    assert desk.clicks.count("btn-header-init") == 2 and desk.engine[CUTOFF] == 1000.0
    assert [entry for entry in desk.log if entry[0] == "raw"] == [] and adapter.ledger.errors == []


def test_an_init_button_that_does_nothing_fails():
    adapter, desk = rig()
    adapter.reset()
    adapter.set_params(filter_cutoff=440.0)
    desk.init_works = False
    adapter.reset()
    assert adapter.ledger.errors == ["INIT: btn-header-init left filter_cutoff (31) at 440, not 1000"]


def test_the_first_init_is_compared_as_well():
    # Compared with the one before it, a wrong INIT would be right from then on.
    adapter, desk = rig()
    desk.init_state[CUTOFF] = 900.0
    adapter.reset()
    assert adapter.ledger.errors == ["INIT: btn-header-init left filter_cutoff (31) at 900, not 1000"]


def test_what_the_layers_share_is_compared_with_the_value_of_layer_a():
    # The engine is read with it for every layer, the table has it once.
    adapter, desk = rig()
    desk.shared = {SUB}
    adapter.reset()
    assert adapter.ledger.errors == []
    desk.init_state[SUB] = 0.5
    adapter.reset()
    (error,) = adapter.ledger.errors
    assert "sub_level (34) at 0.5, not 0" in error


def test_a_parameter_the_table_has_not_is_an_error():
    adapter, desk = rig()
    del desk.defaults[SUB]
    adapter.reset()
    (error,) = adapter.ledger.errors
    assert "sub_level (34) at 0, not nan" in error


def test_the_defaults_are_those_of_param_zig():
    held = engine_defaults()
    assert held[31] == 1000.0 and held[1031] == 1000.0  # the cutoff of every layer
    assert held[5] == 1.0 and 1005 not in held  # the volume is the engine's, not a layer's
    assert [held[265 + 1000 * layer] for layer in range(4)] == [1.0, 0.0, 0.0, 0.0]  # B to D are off


def test_every_block_the_engine_reports_is_known_and_so_are_the_defaults_it_has():
    """The genome was reported and not in the table: every run through the window ended at its first INIT."""
    text = (Path(engine_defaults.__wrapped__.__globals__["ROOT"]) / "src/engine/param.zig").read_text()
    listed = re.search(r"RAW_STATE_RANGES = .*?\n\};", text, re.S).group(0)
    assert listed.count(".{ ") == len(raw_ranges()) >= 6
    held = engine_defaults()
    for first, count in raw_ranges().values():
        assert all(layer * 1000 + number in held for layer in range(4) for number in range(first, first + count))
    # Which blocks begin as something else than 0: a new one has to be told here and in the table.
    begins = text[text.index("pub fn init_defaults() ParamSnapshot {"):]
    assert set(re.findall(r"snap\.values\[(\w+_BASE)", begins[:begins.index("return snap;")])) == {"MOD_MATRIX_BASE", "WT_USER_BASE", "GENOME_BASE"}
    amount = float(re.search(r"snap\.values\[MOD_MATRIX_BASE \+ 2\] = ([\d.]+);", begins).group(1))
    assert amount > 0 and [held[layer * 1000 + n] for layer in range(4) for n in (220, 221, 222, 225)] == [0.0, 0.0, amount, 0.0] * 4
    assert [held[n] for n in (830, 831, 861, 862, 863, 864, 865, 866)] == [1.0, 0.5, 1 / 32, 0.0, -0.3, 0.5, 0.5, 0.0]
    assert held[3863] == -0.3  # on every layer


def test_init_drops_what_waits_and_what_was_moved_under_a_note():
    adapter, desk = rig()
    adapter.note_on(60)
    adapter.set_param("filter_cutoff", 440.0)
    adapter.reset()
    adapter.flush_ui()
    assert desk.engine[CUTOFF] == 1000.0


# ── while something sounds ───────────────────────────────────────────

def record(adapter, seconds, run_id):
    adapter.ws_send(json.dumps({"cmd": "record", "val": seconds, "id_str": run_id}))


def test_a_move_in_a_take_goes_by_its_control_step_by_step():
    adapter, desk = rig()
    record(adapter, 60.0, "run_1")
    steps = [200.0 + 100.0 * i for i in range(41)]
    for value in steps:
        adapter.set_param("filter_cutoff", value)
    assert [entry for entry in desk.log if entry[1] == "set_param"] == [("ui", "set_param", CUTOFF, value) for value in steps]
    assert all(command.get("instant") for command in desk.seen if command["action"] == "set_knob")
    adapter.finish_ui()
    assert adapter.ledger.errors == [] and adapter.ledger.counts() == (1, 0) and raw_sets(desk) == []


@pytest.mark.parametrize("through_the_window", [True, False])
def test_two_values_in_a_row_are_two_to_the_engine_on_either_path(through_the_window, monkeypatch):
    """A volume thrown up and back while a limiter is recorded: the window got both in one moment, and the limiter
    was never down."""
    adapter, desk = rig()
    adapter.internal_mode = not through_the_window
    record(adapter, 60.0, "run_1")
    left = []
    name = "_move" if through_the_window else "_direct"
    go = getattr(adapter, name)
    monkeypatch.setattr(adapter, name, lambda *args: (left.append(time.monotonic()), go(*args)))
    began = time.monotonic()
    adapter.set_param("filter_cutoff", 5000.0)
    adapter.set_param("filter_cutoff", 440.0)
    assert left[1] - left[0] >= transport.AFTER_A_VALUE_S
    assert time.monotonic() - began < 10 * transport.AFTER_A_VALUE_S
    assert [entry[3] for entry in desk.log if entry[1] == "set_param"] == [5000.0, 440.0]


def test_a_move_in_a_take_by_a_wrong_control_fails_that_take():
    adapter, desk = rig(controls(knob_cutoff={"param": 99}))
    record(adapter, 60.0, "run_1")
    adapter.set_param("filter_cutoff", 440.0)
    adapter.finish_ui()
    (error,) = adapter.ledger.errors
    assert "after the move" in error and desk.engine[CUTOFF] == 1000.0
    results = [{"name": "run_take", "objective_score": 10}]
    assert adapter.ledger.charge(results, {}, {"run_take": "run_1"}.get) == 1


RIDE = [(0.4 + 0.025 * i, 200.0 + 100.0 * i) for i in range(41)]


def test_a_ride_goes_by_its_control_in_one_message_with_the_notes():
    adapter, desk = rig()
    record(adapter, 60.0, "run_1")
    late = adapter.ride("filter_cutoff", RIDE, [("on", 0.0, 100, [45])])
    assert late == [pytest.approx(0.0, abs=1e-9)] * 41
    ((testid, points, events),) = desk.rides
    assert testid == "knob-cutoff" and points == [(pytest.approx(1000.0 * at), value) for at, value in RIDE]
    assert events == [{"ms": 0.0, "on": True, "notes": [45], "val": 100}]
    assert [entry for entry in desk.log if entry[1] == "set_param"] == [("ui", "set_param", CUTOFF, value) for _at, value in RIDE]
    adapter.finish_ui()
    assert adapter.ledger.errors == [] and adapter.ledger.counts() == (1, 0) and raw_sets(desk) == []


def test_a_ride_says_how_late_each_value_went():
    adapter, desk = rig()
    desk.ride_late = {7: 31.0}
    record(adapter, 60.0, "run_1")
    late = adapter.ride("filter_cutoff", RIDE)
    assert late[7] == pytest.approx(0.031) and max(late[:7] + late[8:]) < 1e-9


def test_a_ride_by_a_wrong_control_fails_that_take():
    adapter, desk = rig(controls(knob_cutoff={"param": 99}))
    record(adapter, 60.0, "run_1")
    adapter.ride("filter_cutoff", RIDE)
    adapter.finish_ui()
    assert adapter.ledger.errors and desk.engine[CUTOFF] == 1000.0
    results = [{"name": "run_take", "objective_score": 10}]
    assert adapter.ledger.charge(results, {}, {"run_take": "run_1"}.get) == 1


def test_a_ride_of_a_control_that_is_gone_fails_that_take():
    adapter, desk = rig(controls(knob_cutoff={"shown": lambda _engine: False}))
    record(adapter, 60.0, "run_1")
    assert adapter.ride("filter_cutoff", RIDE) == []
    assert "rejected it" in adapter.ledger.errors[0]


@pytest.mark.parametrize("why", ["no window", "no take"])
def test_without_a_window_or_a_take_nothing_rides(why):
    adapter, desk = rig()
    if why == "no window":
        adapter.internal_mode = True
        record(adapter, 60.0, "run_1")
    assert adapter.ride("filter_cutoff", RIDE, [("on", 0.0, 100, [45])]) is None
    assert desk.rides == [] and [entry for entry in desk.log if entry[1] == "set_param"] == []


def test_a_value_set_again_after_the_take_does_not_clear_the_take():
    adapter, _desk = rig(controls(knob_cutoff={"param": 99}))
    record(adapter, 60.0, "run_1")
    adapter.set_param("filter_cutoff", 440.0)
    adapter._take_until = 0.0
    adapter.set_param("filter_cutoff", 2000.0)
    adapter.flush_ui()
    results = [{"name": "run_take", "objective_score": 10}]
    assert adapter.ledger.charge(results, {}, {"run_take": "run_1"}.get) == 1


def test_under_a_held_note_the_engine_has_the_value_at_once_and_the_control_is_not_turned_away():
    adapter, desk = rig()
    adapter.note_on(60)
    adapter.set_param("filter_cutoff", 1000.0)  # what it holds already: no detour, it would be heard
    adapter.set_param("filter_cutoff", 440.0)
    assert [entry[3] for entry in desk.log if entry[1] == "set_param"] == [1000.0, 440.0]
    adapter.flush_ui()
    assert desk.engine[CUTOFF] == 440.0 and adapter.ledger.counts() == (0, 0)  # proved when it is quiet
    adapter.note_off(60)
    adapter.flush_ui()
    assert adapter.ledger.counts() == (1, 0) and adapter.ledger.errors == []


def test_a_switch_under_a_held_note_is_turned_only_when_it_stands_wrong():
    adapter, desk = rig()
    adapter.note_on(60)
    for value in (0.0, 1.0, 1.0):
        adapter.set_param(BYPASS, value)
    assert [entry[3] for entry in desk.log if entry[1] == "set_param"] == [1.0]


def test_a_recording_begins_after_the_controls():
    adapter, desk = rig()
    adapter.set_param("filter_cutoff", 440.0)
    record(adapter, 60.0, "run_1")
    assert [entry[:2] for entry in desk.log] == [("ui", "set_param"), ("raw", "record")]


def test_a_command_waits_for_the_controls_and_is_counted():
    # A scene is saved from what the engine holds: what was set before it has to be there.
    adapter, desk = rig()
    adapter.set_param("filter_cutoff", 440.0)
    adapter.ws_send(json.dumps({"cmd": "scene_save", "idx": 0}))
    assert [entry[:2] for entry in desk.log] == [("ui", "set_param"), ("raw", "scene_save")]
    assert adapter.ledger.direct() == {"command scene_save": "sent by the suite itself"}


# ── without the UI ───────────────────────────────────────────────────

def test_without_the_ui_every_value_goes_straight_at_once_and_is_held_exactly():
    adapter, desk = rig()
    adapter.internal_mode = True
    adapter.set_param("filter_resonance", 0.333)
    assert raw_sets(desk) == [(RESO, 0.333)] and adapter.held("filter_resonance") == 0.333
    adapter.flush_ui()
    assert desk.batches == [] and adapter.ledger.lines() == []


def test_what_a_suite_sets_without_the_ui_in_a_run_through_it_is_counted():
    adapter, _desk = rig()
    adapter.ui_asked, adapter.internal_mode = True, True
    adapter.set_param("filter_cutoff", 440.0)
    assert adapter.ledger.direct() == {"filter_cutoff (31)": "the suite sets it without the UI"}


def test_values_that_wait_when_the_ui_is_left_go_by_their_controls_first():
    adapter, desk = rig()
    adapter.set_param("filter_cutoff", 440.0)
    adapter.internal_mode = True
    assert [entry[:3] for entry in desk.log] == [("ui", "set_param", CUTOFF)]


# ── what is counted, and whom a failure concerns ─────────────────────

def test_a_parameter_without_a_control_is_counted_and_named_and_written_to_the_test():
    adapter, desk = rig()
    adapter.set_params(sub_level=0.5, filter_resonance=0.333)
    assert desk.engine[SUB] == 0.5
    assert adapter.ledger.counts() == (1, 1)
    assert adapter.ledger.lines()[:2] == [
        "1 through the UI and read back, 1 only directly, 0 not set by their control",
        "only directly (the window has no control for it): sub_level (34)"]
    record(adapter, 0.0, "run_1")
    results = [{"name": "T", "objective_score": 10}]
    assert adapter.ledger.charge(results, {"T": ["a"]}, {"a": "run_1"}.get) == 0
    assert results[0]["ui_direct"] == ["sub_level (34)"]
    assert results[0]["ui_rounded"] == ["filter_resonance (32): 0.333 asked for, 0.33 held"]


def test_a_failure_fails_the_tests_of_the_takes_that_follow_until_the_reset():
    adapter, _desk = rig(controls(knob_cutoff={"param": 99}))
    record(adapter, 0.0, "run_0")
    adapter.set_param("filter_cutoff", 440.0)
    adapter.flush_ui()
    record(adapter, 0.0, "run_1")
    adapter.reset()
    record(adapter, 0.0, "run_2")
    results = [{"name": f"T{i}", "objective_score": 10, "passed": True, "detail": "0.1 dB"} for i in range(3)]
    takes = {"a": "run_0", "ui_b": "run_1", "c": "run_2"}
    assert adapter.ledger.charge(results, {"T0": ["a"], "T1": ["b"], "T2": ["c"]}, takes.get) == 1
    assert [result.get("ui_passed") for result in results] == [None, False, None]
    assert results[1]["ui_score"] == 0.0 and "knob-cutoff" in results[1]["ui_detail"] and "0.1 dB" in results[1]["ui_detail"]
    assert results[1]["passed"]  # the internal pass is what it was


def test_a_run_without_the_ui_has_no_lines():
    assert UiLedger().lines() == []


# ── courses: led there, not only arrived ─────────────────────────────

def course(values, step_s=0.05):
    return [(i * step_s, float(value)) for i, value in enumerate(values)]


def same(sent, holds):
    return abs(sent - holds) < 1e-9


def test_a_course_the_engine_follows():
    sent = course(range(40))
    came = [(at + 0.06, value) for at, value in sent[::2]] + [(sent[-1][0] + 0.1, 39.0)]  # told every other value
    assert behind(sent, came, None, same) is None


def test_only_the_end_of_a_course_arrives():
    sent = course(range(40))
    assert behind(sent, [(2.0, 39.0)], 0.0, same) == 0.05  # value 0 is what it held


@pytest.mark.parametrize("still_s, kept_up", [(0.2, True), (0.4, False)])
def test_a_window_that_stands_still_on_the_way(still_s, kept_up):
    # From 1 s on nothing goes out for `still_s`, then everything that waited at once.
    sent = course(range(40))
    came = [(1.0 + still_s if 1.0 <= at < 1.0 + still_s else at, value) for at, value in sent]
    assert (behind(sent, came, None, same) is None) == kept_up


def test_a_short_course_back_to_where_it_began_is_not_taken_for_one_that_arrived():
    assert behind(course([1.0, 2.0, 0.0]), [], 0.0, same) == 0.0


def test_a_course_that_comes_late_all_the_way_is_found():
    sent = course(range(40))
    assert behind(sent, [(at + 0.4, value) for at, value in sent], None, same) == 0.0


def test_a_course_to_and_fro_that_stays_at_one_end_is_found():
    sent = course([i % 2 for i in range(40)], step_s=0.3)
    assert behind(sent, [(0.01, 0.0)], None, same) == 0.3


def test_a_late_course_lasts_until_the_engine_has_the_value():
    sent = course(range(40))  # one each 50 ms, all of them 0.4 s late
    assert caught_up(sent, [(at + 0.4, value) for at, value in sent], 0.0, same) == 0.4
    assert caught_up(sent, [(2.0, 39.0)], 0.05, same) == 2.0  # only the last came
    assert caught_up(sent, [(0.5, 39.0)], 0.05, same) is None  # a value before it was sent is another one's
    assert caught_up(sent, [], 0.0, same) is None


def led(adapter, desk, late_s=0.0):
    record(adapter, 60.0, "run_1")
    desk.late_s = late_s
    for value in (500.0, 1000.0, 2000.0, 4000.0):
        adapter.set_param("filter_cutoff", value)
    adapter._take_until = 0.0
    adapter.finish_ui()


def test_the_values_on_the_way_are_counted():
    adapter, desk = rig()
    led(adapter, desk)
    assert adapter.ledger.errors == [] and adapter.ledger.take_invalid() == {}
    assert any("filter_cutoff (31), 1 courses, the fewest values on the way 4 of 4" in line for line in adapter.ledger.lines())


def test_a_run_with_a_window_that_stood_still_is_repeated_once():
    adapter, desk = rig()
    runs = []

    def run():
        runs.append(len(runs))
        led(adapter, desk, late_s=0.0 if len(runs) > 1 else 1.0)
        return [f"run {len(runs)}"]

    assert run_until_valid(adapter, run) == ["run 2"]
    assert len(runs) == 2 and adapter.ledger.errors == []


def test_a_window_that_stands_still_in_every_run_is_not_measured_and_every_time_is_noted():
    adapter, desk = rig()
    began = time.time()
    run_until_valid(adapter, lambda: led(adapter, desk, late_s=1.0))
    ledger = adapter.ledger
    assert ledger.errors == [] and list(ledger.unmeasured) == [("", "all")] and len(ledger.repeats) == REPEATS
    assert [take for take, *_ in ledger.late] == ["run_1"] * (1 + REPEATS)
    # By the clock of the window's machine, for who watched that one.
    assert all(began + 1000.0 <= begin < end <= time.time() + 1001.0 for _take, begin, end, _what in ledger.late)
    assert sum(line.startswith("WINDOW LATE run_1 ") for line in ledger.lines()) == 1 + REPEATS


def test_a_window_that_was_late_while_its_machine_ran_has_failed():
    adapter, desk = rig()
    desk.machine.at_fault = False
    runs = []
    run_until_valid(adapter, lambda: led(adapter, desk, late_s=0.0 if runs or runs.append(1) else 1.0))
    (error,) = adapter.ledger.errors
    assert error.startswith("run_1: ") and error.endswith("and its machine ran")
    assert adapter.ledger.unjudged == 0


def test_a_window_on_another_machine_is_judged_where_that_one_was_watched(monkeypatch):
    monkeypatch.setenv("WORLDSYNTH_WINDOW_ELSEWHERE", "1")
    adapter, desk = rig()
    desk.machine.at_fault = False  # this machine's watch says nothing about the window's
    runs = []
    run_until_valid(adapter, lambda: led(adapter, desk, late_s=0.0 if runs or runs.append(1) else 1.0))
    assert adapter.ledger.errors == [] and adapter.ledger.unjudged == 1
    assert any("late 1 times on another machine" in line for line in adapter.ledger.lines())


@pytest.mark.parametrize("from_s, for_s, spoils", [(-2.0, 1.0, False), (-0.5, 1.0, True), (0.5, 0.2, False), (0.5, 0.3, True)])
def test_a_page_that_stood_still_in_a_take_spoils_it(from_s, for_s, spoils):
    # A note played through the window comes late then, and nobody else would say so.
    adapter, desk = rig()
    now = time.time()
    record(adapter, 60.0, "run_1")
    desk.gaps = [(now + from_s, now + from_s + for_s)]
    assert bool(adapter.spoilt()) == spoils == bool(adapter.ledger.late)
    assert adapter.spoilt() == {}  # asked for once


def test_a_lost_listener_is_no_proof():
    adapter, desk = rig()
    desk.alive = False
    led(adapter, desk)
    assert list(adapter.ledger.take_invalid()) == ["run_1"]


def test_what_the_engine_tells_is_heard_and_the_whole_state_is_not():
    heard = Arrivals()
    heard.note(b'{"type":"param_values","ids":[31,32],"values":[440.0,0.5]}')
    heard.note(b'{"type":"param_values","full":true,"ids":[31],"values":[1000.0]}')
    assert [value for _at, value in heard.of(31)] == [440.0] and [value for _at, value in heard.of(32)] == [0.5]


# ── the controls the window itself named (data/ui_controls.json) ─────

WAVE, RATE, RATE2, POWER, OCTAVE, PAD, AMOUNT = 51, 50, 56, 28, 194, 297, 141
WINDOW = {
    WAVE: {"testid": "select-lfo-waveform", "kind": "select", "choices": {"0": "Sine", "3": "Triangle", "1": "Saw"}},
    RATE: {"testid": "knob-lfo-rate", "kind": "knob", "via": ["tab-lfo-lfo"]},
    RATE2: {"testid": "knob-step-rate", "kind": "knob", "via": ["tab-lfo-step"]},
    POWER: {"testid": "btn-filter-power", "kind": "toggle", "on": 0, "off": 1},
    OCTAVE: {"testid": "radio-sub-0", "kind": "choice", "choices": {"0": "radio-sub-0", "1": "radio-sub-1", "2": "radio-sub-2"}},
    PAD: {"testid": "canvas-draw", "kind": "surface"},
    AMOUNT: {"testid": "knob-amount", "kind": "knob", "with": "select-warp=Sync"},
}


def window_rig(**changed):
    page = {
        "select-lfo-waveform": {"param": WAVE, "kind": "select", "values": {"Sine": 0.0, "Triangle": 3.0, "Saw": 1.0}},
        "knob-lfo-rate": {"param": RATE, "kind": "knob", "min": 0.0, "max": 20.0, "step": 0.0, "tab": "tab-lfo-lfo"},
        "knob-step-rate": {"param": RATE2, "kind": "knob", "min": 0.0, "max": 20.0, "step": 0.0, "tab": "tab-lfo-step"},
        "btn-filter-power": {"param": POWER, "kind": "toggle", "on": 0.0, "off": 1.0},
        **{f"radio-sub-{n}": {"param": OCTAVE, "kind": "choice", "sets": float(n)} for n in range(3)},
    }
    for name, change in changed.items():
        page[name.replace("_", "-")].update(change)
    desk = Desk(page, {number: 0.0 for number in (WAVE, RATE, RATE2, POWER, OCTAVE, PAD, AMOUNT)})
    adapter = TransportAdapter(desk.send, client=desk, fixture={"ui_window": WINDOW}, read_layer=desk.read, arrivals=desk,
                               defaults=lambda: desk.defaults)
    adapter._ui_layer = 0
    return adapter, desk


WINDOW_KINDS = [("select_lfo_waveform", WAVE, 3), ("knob_lfo_rate", RATE, 5.0), ("knob_step_rate", RATE2, 5.0),
                ("btn_filter_power", POWER, 1.0), ("radio_sub_2", OCTAVE, 2)]


KEYS = 218


def key_frames_rig(monkeypatch, stands, less="btn-key-less"):
    """The key frames of the wavetable: the buttons 3 and 4 bring a frame into use, the one beside them takes one away."""
    monkeypatch.setitem(WINDOW, KEYS, {"testid": "btn-key-3", "kind": "choice", "choices": {"3": "btn-key-3", "4": "btn-key-4"},
                                       **({"less": less} if less else {})})
    page = {"btn-key-3": {"param": KEYS, "kind": "choice", "sets": 3.0, "adds": True},
            "btn-key-4": {"param": KEYS, "kind": "choice", "sets": 4.0, "adds": True},
            "btn-key-less": {"param": KEYS, "kind": "less"}}
    desk = Desk(page, {KEYS: float(stands)})
    adapter = TransportAdapter(desk.send, client=desk, fixture={"ui_window": WINDOW}, read_layer=desk.read, arrivals=desk,
                               defaults=lambda: desk.defaults)
    adapter._ui_layer = 0
    return adapter, desk


@pytest.mark.parametrize("stands", [1, 2, 3, 4])
@pytest.mark.parametrize("value", [1, 2, 3, 4])
def test_a_row_that_only_adds_goes_down_by_the_button_beside_it(monkeypatch, stands, value):
    adapter, desk = key_frames_rig(monkeypatch, stands)
    adapter.set_param(KEYS, value)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and desk.engine[KEYS] == value and raw_sets(desk) == []


@pytest.mark.parametrize("value", [0, 1.5, 5])
def test_a_row_that_only_adds_reaches_no_count_it_has_not(monkeypatch, value):
    adapter, desk = key_frames_rig(monkeypatch, 2)
    adapter.set_param(KEYS, value)
    adapter.flush_ui()
    assert desk.clicks == [] and "not to" in str(adapter.ledger.errors) + str(vars(adapter.ledger))


def test_without_the_button_beside_it_the_row_does_not_reach_one(monkeypatch):
    adapter, desk = key_frames_rig(monkeypatch, 2, less=None)
    adapter.set_param(KEYS, 1)
    adapter.flush_ui()
    assert desk.clicks == [] and "not to 1" in str(adapter.ledger.errors) + str(vars(adapter.ledger))


@pytest.mark.parametrize("testid, what, value", WINDOW_KINDS)
def test_a_control_the_window_named_sets_its_parameter(testid, what, value):
    adapter, desk = window_rig()
    adapter.set_param(what, value)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and desk.engine[what] == value and raw_sets(desk) == []


@pytest.mark.parametrize("testid, what, value", WINDOW_KINDS)
def test_a_control_the_window_named_fails_on_another_parameter(testid, what, value):
    adapter, desk = window_rig(**{testid: {"param": 99}})
    adapter.set_param(what, value)
    adapter.flush_ui()
    assert len(adapter.ledger.errors) == 1 and raw_sets(desk) == []


@pytest.mark.parametrize("testid, what, value", WINDOW_KINDS)
def test_a_value_that_stands_already_is_proved_for_them_too(testid, what, value):
    adapter, _desk = window_rig(**{testid: {"dead": True}})
    adapter.set_param(what, 0.0)
    adapter.flush_ui()
    # The dead one of a row is found when its own button is asked for, the others when they are.
    assert len(adapter.ledger.errors) == (0 if what == OCTAVE else 1)


def test_controls_behind_two_tabs_are_both_reached():
    adapter, desk = window_rig()
    adapter.setup([(RATE, 5.0), (RATE2, 6.0)])
    assert adapter.ledger.errors == [] and (desk.engine[RATE], desk.engine[RATE2]) == (5.0, 6.0)
    adapter.setup([(RATE, 7.0)])
    assert adapter.ledger.errors == [] and desk.engine[RATE] == 7.0


@pytest.mark.parametrize("wired", [True, False])
def test_one_test_id_behind_two_tabs_is_proved_for_each_parameter(wired, monkeypatch):
    monkeypatch.setitem(WINDOW, RATE2, {**WINDOW[RATE2], "testid": "knob-lfo-rate"})
    adapter, desk = window_rig()
    first = desk.controls["knob-lfo-rate"]
    desk.controls["knob-lfo-rate"] = [first, {**first, "param": RATE2 if wired else RATE, "tab": "tab-lfo-step"}]
    adapter.set_param(RATE, 5.0)
    adapter.flush_ui()
    assert adapter.ledger.errors == []
    adapter.set_param(RATE2, 0.0)  # what the engine holds already: only turning the control away finds the wrong wire
    adapter.flush_ui()
    assert (adapter.ledger.errors == []) == wired


def test_a_parameter_with_a_control_the_suites_cannot_work_is_no_silent_direct_one():
    adapter, desk = window_rig()
    adapter.set_param(PAD, 0.5)
    (error,) = adapter.ledger.errors
    assert "canvas-draw sets it in the window" in error and adapter.ledger.counts() == (0, 0)


# Where a suite leaves the window on purpose, and why.
LEAVES_THE_WINDOW = {
    "filters.py": 1,      # the taste gate's first take: its patch is set, only the notes of that take go straight
    "stress.py": 1,       # a client that reads nothing: the window's connection is dropped with it
    "scene_morph.py": 2,  # scenes and the morph pad have controls in the window, the suite does not work them yet
}


def test_no_suite_sets_its_sounds_past_the_window():
    """A suite that switches to the direct way and stays there passes on the UI path without a control moved
    (the oscillator and filter suites did so for every sound)."""
    suites = Path(__file__).resolve().parents[1] / "suites"
    found = {path.name: count for path in sorted(suites.glob("*.py"))
             if (count := len(re.findall(r"\binternal_mode = True\b", path.read_text())))}
    assert found == LEAVES_THE_WINDOW


def test_an_amount_whose_kind_is_off_is_no_evidence_and_no_failure_while_it_holds_its_value():
    adapter, _desk = window_rig()
    adapter.set_param(AMOUNT, 0.0)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and adapter.ledger.counts() == (0, 0)
    assert any("not proved (shown with select-warp=Sync)" in line for line in adapter.ledger.lines())
    assert adapter.held(AMOUNT) == 0.0


def test_an_amount_whose_kind_is_off_cannot_be_set():
    adapter, desk = window_rig()
    adapter.set_param(AMOUNT, 0.5)
    adapter.flush_ui()
    (error,) = adapter.ledger.errors
    assert "not in the page: it is shown with select-warp=Sync" in error and raw_sets(desk) == []


def test_a_disabled_control_is_a_failure_unless_its_value_stands():
    adapter, desk = window_rig(btn_filter_power={"disabled": True})
    adapter.set_param(POWER, 1.0)
    adapter.flush_ui()
    (error,) = adapter.ledger.errors
    assert "is disabled" in error and raw_sets(desk) == []
    adapter, _desk = window_rig(btn_filter_power={"disabled": True})
    adapter.set_param(POWER, 0.0)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and adapter.ledger.counts() == (0, 0)
    assert any("its control is disabled" in line for line in adapter.ledger.lines())


@pytest.mark.parametrize("told", [True, False])
def test_what_a_control_moves_besides_is_right_only_where_it_says_so(told, monkeypatch):
    monkeypatch.setitem(WINDOW, POWER, {**WINDOW[POWER], **({"moves": [RATE]} if told else {})})
    adapter, desk = window_rig(btn_filter_power={"brings": {RATE: 9.0}})
    adapter.set_param(RATE, 5.0)
    adapter.set_param(POWER, 1.0)
    adapter.flush_ui()
    if told:  # and what the suite asked for stands in the end, brought by its own control
        assert adapter.ledger.errors == [] and desk.engine[RATE] == 5.0 and raw_sets(desk) == []
    else:
        assert any("by btn-filter-power" in error for error in adapter.ledger.errors)


@pytest.mark.parametrize("told", [True, False])
@pytest.mark.parametrize("testid, number, value", [("knob-lfo-rate", RATE, 5.0), ("btn-filter-power", POWER, 1.0)])
def test_what_a_control_leads_stays_where_it_brings_it(testid, number, value, told, monkeypatch):
    # The place between the scenes and the switch of the morph: what the scenes hold follows, and is not set back.
    monkeypatch.setitem(WINDOW, number, {**WINDOW[number], **({"leads": [RATE2]} if told else {})})
    adapter, desk = window_rig(**{testid.replace("-", "_"): {"brings": {RATE2: 9.0}}})
    adapter.set_param(RATE2, 5.0)
    adapter.flush_ui()
    adapter.set_param(number, value)
    adapter.flush_ui()
    assert desk.engine[number] == value and desk.engine[RATE2] == 9.0 and raw_sets(desk) == []
    assert [f"by {testid}" in error for error in adapter.ledger.errors] == ([] if told else [True])


def test_a_third_is_found_in_a_row_written_with_six_digits(monkeypatch):
    monkeypatch.setitem(WINDOW, OCTAVE, {"testid": "radio-sub-0", "kind": "choice", "choices": {"0": "radio-sub-0", "0.333333": "radio-sub-1", "1": "radio-sub-2"}})
    adapter, desk = window_rig(radio_sub_1={"sets": 1 / 3})
    adapter.set_param(OCTAVE, 1 / 3)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and desk.engine[OCTAVE] == 1 / 3


# ── an engine that does not answer ────────────────────────────────────

def silent_for(desk, times: int):
    """The desk's read, without an answer the first `times` times."""
    left = [times]

    def read(layer):
        if left[0]:
            left[0] -= 1
            raise TimeoutError("no answer")
        return desk.read(layer)
    return read


def test_a_read_without_an_answer_is_asked_again_and_counted():
    adapter, desk = rig()
    adapter._ask_layer = silent_for(desk, 2)
    adapter.set_param("filter_resonance", 0.33)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and desk.engine[RESO] == 0.33 and adapter.ui_sync_retries == 2


def test_an_engine_that_never_answers_ends_the_run():
    adapter, desk = rig()
    adapter._ask_layer = silent_for(desk, transport.UI_SYNC_ATTEMPTS)
    adapter.set_param("filter_resonance", 0.33)
    with pytest.raises(TimeoutError):
        adapter.flush_ui()


@pytest.mark.parametrize("arrives", [True, False])
def test_the_time_the_engine_stands_still_is_not_the_controls(arrives, monkeypatch):
    class Clock:
        now = 100.0
        monotonic = staticmethod(lambda: Clock.now)

        @staticmethod
        def sleep(seconds):
            Clock.now += seconds

    adapter, _desk = rig()
    reads = []

    def read(layer):
        reads.append(Clock.now)
        Clock.now += 7.0 if len(reads) == 1 else 0.002  # it stood still in the first
        return {RESO: 0.333 if arrives and len(reads) > 1 else 0.0}

    adapter._ask_layer = read
    monkeypatch.setattr(transport, "READ_BACK_S", 2.0)
    monkeypatch.setattr(transport, "time", Clock)
    held = adapter._read_until(0, lambda now: now[RESO] == 0.333)
    if arrives:
        assert held[RESO] == 0.333 and len(reads) == 2
    else:  # and a control that never brings its value has its two seconds, not more; the long read counts as a slow one
        assert held[RESO] == 0.0 and 2.0 - 5 * transport.READ_AGAIN_S <= reads[-1] - reads[0] - 7.0 <= 2.0


def test_what_follows_past_the_window_waits_until_the_engine_holds_the_value(monkeypatch):
    adapter, _desk = rig()
    monkeypatch.setattr(transport, "READ_BACK_S", 2.0)
    answers = [{RESO: 0.0}, {RESO: 0.0}, {RESO: 0.251}]
    asked = []

    def read(layer):
        asked.append(layer)
        return answers[min(len(asked), len(answers)) - 1]

    adapter._ask_layer = read
    assert adapter.engine_holds(RESO, 0.25, near=0.01) and len(asked) == 3
    asked.clear()
    assert adapter.engine_holds(2 * transport.LAYER_STRIDE + RESO, 0.25, near=0.01) and set(asked) == {2}


def test_a_value_that_never_comes_is_not_held(monkeypatch):
    adapter, _desk = rig()
    monkeypatch.setattr(transport, "READ_BACK_S", 0.05)
    adapter._ask_layer = lambda layer: {RESO: 0.0}
    assert not adapter.engine_holds(RESO, 0.25, near=0.01)


def test_without_the_window_nothing_is_waited_for():
    adapter, _desk = rig()
    adapter.internal_mode = True
    adapter._ask_layer = lambda layer: pytest.fail("the engine was asked")
    assert adapter.engine_holds(RESO, 0.25, near=0.01)


# ── what a wrong control could hide behind ───────────────────────────

def charged(adapter, *takes) -> list[str]:
    """Which of these takes carry a failure."""
    return [take for take in takes if adapter.ledger.charge([{"name": take, "objective_score": 10}], {}, {take: take}.get)]


def end_of_take(adapter):
    adapter._take_until = 0.0


@pytest.mark.parametrize("leave", ["reset", "init", "preset", "internal"])
def test_what_a_wrong_knob_moved_in_a_take_is_compared_before_it_is_thrown_away(leave):
    adapter, desk = rig(controls(knob_reso={"param": SUB}))
    record(adapter, 60.0, "run_1")
    adapter.set_param(RESO, 0.5)
    end_of_take(adapter)
    if leave == "preset":
        adapter.ws_send(json.dumps({"cmd": "preset_load", "id_str": "x"}))
    elif leave == "internal":
        adapter.internal_mode = True
    else:
        adapter.reset() if leave == "reset" else adapter.init_preset()
    assert any("knob-reso asked for 0.5, the engine holds 0" in error and "after the move" in error for error in adapter.ledger.errors)
    assert charged(adapter, "run_1", "run_2") == ["run_1"]


@pytest.mark.parametrize("leave", ["reset", "internal"])
def test_the_same_under_a_held_note_and_a_right_knob_passes(leave):
    for wired, errors in ((SUB, 2), (RESO, 0)):  # wired wrongly: its own value is missing, and another one moved
        adapter, desk = rig(controls(knob_reso={"param": wired}))
        adapter.note_on(60)
        adapter.set_param(RESO, 0.5)
        if leave == "reset":
            adapter.reset()
        else:
            adapter.internal_mode = True
        assert len(adapter.ledger.errors) == errors, adapter.ledger.errors


def test_a_take_begun_after_a_move_under_a_held_note_carries_its_failure():
    adapter, _desk = rig(controls(knob_reso={"param": SUB}))
    adapter.note_on(60)
    adapter.set_param(RESO, 0.5)
    record(adapter, 60.0, "run_1")
    adapter.finish_ui()
    assert charged(adapter, "run_1") == ["run_1"]


def test_every_take_a_wrong_knob_was_moved_in_carries_it():
    adapter, _desk = rig(controls(knob_reso={"param": SUB}))
    adapter.note_on(60)
    for take, value in (("run_1", 0.4), ("run_2", 0.5)):
        record(adapter, 60.0, take)
        adapter.set_param(RESO, value)
        end_of_take(adapter)
    adapter.finish_ui()
    assert charged(adapter, "run_1", "run_2") == ["run_1", "run_2"]


def test_what_moved_behind_a_tab_is_compared_before_it_is_thrown_away():
    adapter, desk = rig()
    adapter.fixture = {**FIXTURE, "ui_window": {SUB: {"testid": "knob-sub", "kind": "knob", "via": ["tab-voice"]}}}
    desk.controls["knob-sub"] = {"param": 99, "kind": "knob", "min": 0.0, "max": 1.0, "step": 0.01, "tab": "tab-voice"}
    record(adapter, 60.0, "run_1")
    adapter.set_param(SUB, 0.5)
    desk.tab = "tab-lfo-lfo"
    adapter._shown = ()
    end_of_take(adapter)
    adapter.reset()
    assert any("knob-sub asked for 0.5" in error for error in adapter.ledger.errors) and charged(adapter, "run_1") == ["run_1"]


@pytest.mark.parametrize("stood", [0.5, 0.2])
def test_a_second_parameter_a_knob_sets_shows_wherever_it_stood(stood):
    """Turned to another value first and back, the second one is where it was, if that was the value asked for."""
    adapter, desk = rig(None, {RESO: 0.5, SUB: stood})
    set_one = desk._from_ui

    def set_two(control, value):
        set_one(control, value)
        if control["param"] == RESO:
            desk.engine[SUB] = float(value)
    desk._from_ui = set_two
    adapter.set_param(RESO, 0.5)
    adapter.flush_ui()
    (error,) = adapter.ledger.errors
    assert "sub_level (34): moved from" in error and "by knob-reso" in error


def moves_beside(desk, number, value=None):
    """knob-reso sets `number` as well: to its own value, or always to `value`."""
    set_one = desk._from_ui

    def set_two(control, own):
        set_one(control, own)
        if control["param"] == RESO:
            desk.engine[number] = float(own if value is None else value)
    desk._from_ui = set_two


@pytest.mark.parametrize("leave", ["flush", "reset", "internal"])
@pytest.mark.parametrize("value", [None, 0.9])
@pytest.mark.parametrize("sounding", ["take", "note"])
def test_a_second_parameter_a_knob_moved_while_something_sounded_fails_the_take(leave, value, sounding):
    adapter, desk = rig()
    moves_beside(desk, SUB, value)
    if sounding == "note":
        adapter.note_on(60)
        adapter.set_param(RESO, 0.4)
    record(adapter, 60.0, "run_1")
    adapter.set_param(RESO, 0.5)
    end_of_take(adapter)
    adapter._held.clear()
    if leave == "internal":
        adapter.internal_mode = True
    else:
        adapter.flush_ui() if leave == "flush" else adapter.reset()
    (error,) = adapter.ledger.errors
    assert f"sub_level (34): moved from 0.0 to {value or 0.5:g} by knob-reso" in error
    assert charged(adapter, "run_1") == ["run_1"]


def test_of_two_knobs_moved_in_a_take_the_one_proved_alone_is_not_suspected():
    adapter, desk = rig()
    adapter.set_param("filter_cutoff", 500.0)
    adapter.flush_ui()
    moves_beside(desk, SUB, 0.9)
    record(adapter, 60.0, "run_1")
    adapter.set_param("filter_cutoff", 600.0)
    adapter.set_param(RESO, 0.5)
    end_of_take(adapter)
    adapter.reset()
    (error,) = adapter.ledger.errors
    assert "by knob-reso while" in error


def test_a_knob_of_layer_b_that_moves_layer_a_in_a_take_fails():
    adapter, desk = rig(None, {1000 + number: value for number, value in rig()[1].engine.items()})
    adapter.set_param(1000 + CUTOFF, 500.0)
    adapter.flush_ui()
    moves_beside(desk, SUB, 0.9)
    record(adapter, 60.0, "run_1")
    adapter.set_param(1000 + RESO, 0.5)
    end_of_take(adapter)
    adapter.reset()
    (error,) = adapter.ledger.errors
    assert "sub_level (34): moved from 0.0 to 0.9 by knob-reso" in error


@pytest.mark.parametrize("beside", ["direct", "moves", "leads", "scene"])
def test_what_is_set_beside_a_knob_in_a_take_for_a_reason_is_no_second_parameter(beside):
    adapter, desk = rig()
    if beside in ("moves", "leads"):
        moves_beside(desk, SUB)
        adapter.fixture = {**FIXTURE, "ui_window": {RESO: {"testid": "knob-reso", "kind": "knob", beside: [SUB]}}}
        adapter.fixture["ui_knobs"] = {CUTOFF: "knob-cutoff"}
    record(adapter, 60.0, "run_1")
    adapter.set_param(RESO, 0.5)
    if beside == "direct":
        adapter.set_param("sub_level", 0.7)  # the window has no control for it
    elif beside == "scene":
        adapter.ws_send(json.dumps({"cmd": "scene_recall", "val": 1}))
        desk.engine[SUB] = 0.7
    end_of_take(adapter)
    adapter.reset()
    assert adapter.ledger.errors == []
    # Whether the knob moved a second one as well is not known after a scene, and that is said.
    result = {"name": "run_1", "objective_score": 10}
    adapter.ledger.charge([result], {}, {"run_1": "run_1"}.get)
    assert ("may set parameters itself" in str(result.get("ui_not_proved"))) == (beside == "scene")


@pytest.mark.parametrize("command", ["scene_save", "tuning_load", "mseg_set", "seq_set", "audio_in_file"])
def test_a_command_that_sets_no_parameter_hides_no_second_one(command):
    adapter, desk = rig()
    moves_beside(desk, SUB, 0.9)
    record(adapter, 60.0, "run_1")
    adapter.set_param(RESO, 0.5)
    adapter.ws_send(json.dumps({"cmd": command}))
    end_of_take(adapter)
    adapter.flush_ui()
    (error,) = adapter.ledger.errors
    assert "sub_level (34): moved from 0.0 to 0.9 by knob-reso" in error
    assert charged(adapter, "run_1") == ["run_1"]


def test_a_second_parameter_of_a_layer_first_worked_in_the_take_is_found():
    adapter, desk = rig(values={2031: 1000.0, 2032: 0.0, 2034: 0.0})
    set_one = desk._from_ui

    def set_two(control, own):
        set_one(control, own)
        if control["param"] == RESO:
            desk.engine[2034] = 0.9
    desk._from_ui = set_two
    record(adapter, 60.0, "run_1")
    adapter.set_param(2032, 0.5)
    end_of_take(adapter)
    adapter.flush_ui()
    (error,) = adapter.ledger.errors
    assert "moved from 0.0 to 0.9 by knob-reso" in error
    assert charged(adapter, "run_1") == ["run_1"]


def test_the_layers_are_those_of_the_engine():
    assert {param_id // transport.LAYER_STRIDE for param_id in engine_defaults()} == set(range(transport.LAYER_COUNT))


def test_a_dead_knob_moved_to_what_the_engine_held_is_not_proved_for_its_take():
    """It changed nothing, and neither would a right one have: the take is what it should be, its knob proved nothing."""
    adapter, desk = rig(controls(knob_reso={"dead": True}), {RESO: 0.5})
    record(adapter, 60.0, "run_1")
    adapter.set_param(RESO, 0.5)
    end_of_take(adapter)
    adapter.reset()
    record(adapter, 60.0, "run_2")
    results = [{"name": "run_1", "objective_score": 10}, {"name": "run_2", "objective_score": 10}]
    assert adapter.ledger.charge(results, {}, {"run_1": "run_1", "run_2": "run_2"}.get) == 0
    (not_proved,) = results[0]["ui_not_proved"]
    assert "filter_resonance (32): knob-reso was moved while something sounded only" in not_proved and "ui_not_proved" not in results[1]
    assert any("its control not proved" in line and "filter_resonance" in line for line in adapter.ledger.lines())


def test_a_knob_moved_in_a_take_and_proved_later_is_proved_for_that_take():
    adapter, desk = rig()
    record(adapter, 60.0, "run_1")
    adapter.set_param(RESO, 0.5)
    end_of_take(adapter)
    adapter.reset()
    adapter.set_param(RESO, 0.3)
    adapter.flush_ui()
    results = [{"name": "run_1", "objective_score": 10}]
    adapter.ledger.charge(results, {}, {"run_1": "run_1"}.get)
    assert adapter.ledger.errors == [] and "ui_not_proved" not in results[0]


def test_a_knob_of_layer_b_that_sets_layer_a_too_fails():
    adapter, desk = rig(None, {1000 + number: value for number, value in rig()[1].engine.items()})
    set_one = desk._from_ui

    def set_both(control, value):
        set_one(control, value)
        if control["param"] == RESO:
            desk.engine[RESO] = float(value)
    adapter.set_param(1000 + RESO, 0.5)
    desk._from_ui = set_both
    adapter.flush_ui()
    (error,) = adapter.ledger.errors
    assert "filter_resonance (32) of layer A: moved from 0.0 to 0.5 by knob-reso" in error


def test_a_shared_parameter_set_from_layer_b_is_no_second_one():
    adapter, desk = rig()
    desk.shared = set(desk.engine)
    desk._from_ui = lambda control, value: desk.engine.__setitem__(control["param"], float(value))
    adapter.set_param(1000 + RESO, 0.5)
    adapter.flush_ui()
    assert adapter.ledger.errors == []


@pytest.mark.parametrize("sounding", [False, True])
def test_a_knob_that_ends_before_the_engine_does_fails(sounding):
    adapter, desk = rig(controls(knob_cutoff={"max": 500.0}))
    if sounding:
        record(adapter, 60.0, "run_1")
    adapter.set_param("filter_cutoff", 5000.0)
    if not sounding:
        adapter.flush_ui()
        record(adapter, 60.0, "run_1")
    adapter.finish_ui()
    assert any("knob-cutoff ends at 500, 5000 asked for; the engine takes 20 to 20000" in error for error in adapter.ledger.errors)
    assert charged(adapter, "run_1") == ["run_1"]


def test_a_knob_that_ended_on_its_way_through_a_take_fails():
    adapter, _desk = rig(controls(knob_cutoff={"max": 500.0}))
    record(adapter, 60.0, "run_1")
    for value in (400.0, 5000.0, 300.0):
        adapter.set_param("filter_cutoff", value)
    adapter.finish_ui()
    assert any("knob-cutoff ends at 500, 5000 asked for" in error and "on its way" in error for error in adapter.ledger.errors)


def test_a_knob_that_ends_early_for_a_reason_is_named_only():
    adapter, _desk = rig(controls(knob_cutoff={"max": 500.0}))
    adapter.fixture = {**FIXTURE, "ui_ends_before_the_engine": {CUTOFF: "a reason"}}
    adapter.set_param("filter_cutoff", 5000.0)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and any("the control ends at 500" in line for line in adapter.ledger.lines())


def test_what_is_brought_back_past_the_controls_is_named():
    adapter, desk = rig(controls(select_tier={"brings": {SUB: 0.9}}))
    adapter.set_param(SUB, 0.3)
    adapter.ledger = UiLedger()
    adapter.set_param(SPAN, 2)
    adapter.flush_ui()
    assert desk.engine[SUB] == 0.3 and "sub_level (34)" in adapter.ledger.direct()


@pytest.mark.parametrize("late_s", [0.0, 1.0])
def test_a_course_is_judged_also_when_its_parameter_is_set_back_before_anything_else(late_s):
    adapter, desk = rig()
    record(adapter, 60.0, "run_1")
    desk.late_s = late_s
    for value in (500.0, 1000.0, 2000.0, 4000.0):
        adapter.set_param("filter_cutoff", value)
    adapter._take_until = 0.0
    adapter.set_param("filter_cutoff", 1000.0)  # home again, as a suite does after its last ride
    adapter.finish_ui()
    assert adapter.ledger.errors == [] and adapter.held("filter_cutoff") == 1000.0
    assert list(adapter.ledger.take_invalid()) == (["run_1"] if late_s else [])
    assert any("filter_cutoff (31), 1 courses" in line for line in adapter.ledger.lines())


def on_time(_sent_s):
    return 0.12


def late_all_the_way(_sent_s):
    return 0.32


def stands_at_the_end(sent_s):
    """The window stands still from 0.2 s before the end of the recording, for 0.4 s, and then sends what waited."""
    return 3.2 - sent_s if 2.8 <= sent_s < 3.2 else 0.0


def stands_before_the_turn(sent_s):
    """The same from 0.4 s before the end on."""
    return 3.2 - sent_s if 2.6 <= sent_s < 3.2 else 0.0


@pytest.mark.parametrize("delay, up_steps, invalid", [(on_time, 60, []), (late_all_the_way, 60, ["run_1"]), (stands_at_the_end, 60, ["run_1"]),
                                                      (on_time, 93, []), (stands_before_the_turn, 93, ["run_1"])])
def test_a_sweep_that_goes_on_after_the_recording_is_judged_by_what_was_sent_in_it(monkeypatch, delay, up_steps, invalid):
    # A recording of 3 s, the sweep up and down again from 0.3 s on, a value every 30 ms. With 60 steps up it turns in the recording, with 93 just
    # after the end: the values of the way back are those of the way there.
    clock = [1000.0]
    monkeypatch.setattr(time, "monotonic", lambda: clock[0])
    adapter, desk = rig()
    adapter._held.add(60)
    record(adapter, 3.0, "run_1")
    began, up = clock[0], [200.0 + 7800.0 * i / (up_steps - 1) for i in range(up_steps)]
    for i, value in enumerate([*up, *up[::-1]]):
        clock[0] = began + 0.3 + 0.03 * i
        desk.late_s = delay(clock[0] - began)
        adapter.set_param("filter_cutoff", value)
    clock[0] += 0.5
    adapter._held.discard(60)
    adapter.finish_ui()
    assert adapter.ledger.errors == []
    assert list(adapter.ledger.take_invalid()) == invalid


def test_a_drawing_that_holds_the_value_already_is_no_failure_and_any_other_value_is():
    for value, errors in ((0.0, 0), (0.5, 1)):
        adapter, desk = rig()
        adapter.fixture = {**FIXTURE, "ui_window": {SUB: {"testid": "canvas-sub", "kind": "surface"}}}
        adapter.set_param("sub_level", value)
        adapter.flush_ui()
        assert len(adapter.ledger.errors) == errors, value
        assert desk.engine[SUB] == value
        assert any("drawn by hand, and it stands at that value" in line for line in adapter.ledger.lines()) == (errors == 0)
