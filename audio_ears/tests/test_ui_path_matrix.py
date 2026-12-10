"""On the UI path a route of the matrix is made by its cell, and what a switch brings is worked after the switch."""
import pytest

from audio_ears.core import transport
from audio_ears.core.transport import TransportAdapter
from audio_ears.tests.ui_desk import Desk

LFO, MSEG1, CUTOFF, PITCH = 0, 19, 0, 2
SLOT0, SLOT1 = 220, 223
CELLS = {"0 0": "cell-mod-lfo-1-cutoff", "0 2": "cell-mod-lfo-1-pitch", "19 2": "cell-mod-mseg-1-pitch", "19 0": "cell-mod-mseg-1-cutoff"}
SYNC, TIME, BEATS = 317, 318, 319
WINDOW = {
    SLOT0: {"testid": "cell-mod-lfo-1-cutoff", "kind": "route", "cells": CELLS},
    SYNC: {"testid": "btn-mseg-sync", "kind": "toggle", "on": 1, "off": 0},
    TIME: {"testid": "field-mseg-time", "kind": "knob"},
    BEATS: {"testid": "select-mseg-beats", "kind": "select", "with": "btn-mseg-sync", "choices": {"8": "1/4", "14": "1/1"}},
}


@pytest.fixture(autouse=True)
def quick(monkeypatch):
    monkeypatch.setattr(transport, "READ_BACK_S", 0.0)
    monkeypatch.setattr(transport, "UI_FOLLOWS_S", 0.01)


def rig(values=None):
    desk = Desk({
        "btn-mseg-sync": {"param": SYNC, "kind": "toggle"},
        "field-mseg-time": {"param": TIME, "kind": "knob", "min": 0.001, "max": 60.0, "step": 0.0, "needs": {SYNC: 0.0}},
        "select-mseg-beats": {"param": BEATS, "kind": "select", "values": {"1/4": 8.0, "1/1": 14.0}, "needs": {SYNC: 1.0}},
    }, {**{number: 0.0 for number in range(220, 244)}, SYNC: 0.0, TIME: 1.0, BEATS: 14.0, **(values or {})})
    desk.cells = {testid: tuple(int(part) for part in key.split()) for key, testid in CELLS.items()}
    adapter = TransportAdapter(desk.send, client=desk, fixture={"ui_window": WINDOW}, read_layer=desk.read, arrivals=desk,
                               defaults=lambda: desk.defaults)
    adapter._ui_layer = 0
    return adapter, desk


def route(adapter, source, target, amount, slot=0):
    for field, value in enumerate((source, target, amount)):
        adapter.set_param(SLOT0 + 3 * slot + field, value)
    adapter.flush_ui()


def slot(desk, number=0):
    return tuple(desk.engine[SLOT0 + 3 * number + field] for field in range(3))


def raw(desk):
    return [entry for entry in desk.log if entry[:2] == ("raw", "set_param")]


def test_a_route_is_made_by_its_cell_and_read_back():
    adapter, desk = rig()
    route(adapter, MSEG1, PITCH, 6.0)
    assert adapter.ledger.errors == [] and slot(desk) == (MSEG1, PITCH, 6.0) and raw(desk) == []
    assert (adapter.held(SLOT0), adapter.held(SLOT0 + 1), adapter.held(SLOT0 + 2)) == (MSEG1, PITCH, 6.0)
    assert adapter.ledger.counts()[0] == 3


def test_a_cell_that_makes_another_route_fails():
    adapter, desk = rig()
    desk.cells["cell-mod-mseg-1-pitch"] = (MSEG1 + 1, PITCH)
    route(adapter, MSEG1, PITCH, 6.0)
    (error,) = adapter.ledger.errors
    assert "cell-mod-mseg-1-pitch made" in error and raw(desk) == []


def test_a_route_the_engine_holds_already_goes_out_and_in_again_once():
    adapter, desk = rig({SLOT0: MSEG1, SLOT0 + 1: PITCH, SLOT0 + 2: 6.0})
    route(adapter, MSEG1, PITCH, 6.0)
    assert adapter.ledger.errors == [] and slot(desk) == (MSEG1, PITCH, 6.0) and desk.clicks.count("btn-mod-delete") == 1
    route(adapter, MSEG1, PITCH, 6.0)
    assert desk.clicks.count("btn-mod-delete") == 1
    adapter, desk = rig({SLOT0: MSEG1, SLOT0 + 1: PITCH, SLOT0 + 2: 6.0})
    desk.cells["cell-mod-mseg-1-pitch"] = (LFO, PITCH)  # dead for this route: it would have passed
    route(adapter, MSEG1, PITCH, 6.0)
    # The slot is named, and so is the route the cell made beside it.
    assert adapter.ledger.errors[0].startswith("parameter 222: slot 0: ") and adapter.ledger.counts()[0] == 0
    assert [error.split(":")[0] for error in adapter.ledger.errors[1:]] == ["parameter 224", "parameter 225"]


def test_a_route_gives_way_to_another_and_to_none():
    adapter, desk = rig()
    route(adapter, LFO, CUTOFF, 1.0)
    route(adapter, MSEG1, PITCH, -2.5)
    assert adapter.ledger.errors == [] and slot(desk) == (MSEG1, PITCH, -2.5)
    adapter.set_param(SLOT0 + 2, 0.0)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and slot(desk)[2] == 0.0 and raw(desk) == []


def test_slots_are_filled_from_the_first_as_the_window_does():
    adapter, desk = rig()
    for number, value in enumerate((LFO, CUTOFF, 1.0, MSEG1, PITCH, 6.0)):
        adapter.set_param(SLOT0 + number, value)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and (slot(desk), slot(desk, 1)) == ((LFO, CUTOFF, 1.0), (MSEG1, PITCH, 6.0))
    adapter, desk = rig()
    route(adapter, MSEG1, PITCH, 6.0, slot=1)
    (error,) = adapter.ledger.errors
    assert "the lowest free slot, 0, not 1" in error and slot(desk) == (0.0, 0.0, 0.0)


def test_an_empty_slot_that_is_to_stay_empty_takes_no_click():
    adapter, desk = rig()
    for number in range(8):
        adapter.set_param(SLOT0 + 3 * number + 2, 0.0)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and desk.clicks == [] and adapter.ledger.counts() == (0, 0)


def test_an_amount_the_cell_brings_itself_is_still_brought_by_the_slider():
    adapter, desk = rig()
    route(adapter, MSEG1, PITCH, 0.5)  # what a click on an empty cell makes
    assert adapter.ledger.errors == [] and slot(desk) == (MSEG1, PITCH, 0.5)
    assert 0.25 in [value for way, what, number, value in desk.log if number == SLOT0 + 2]

    adapter, desk = rig()
    desk._apply = lambda command: True  # a slider that does nothing
    route(adapter, MSEG1, PITCH, 0.5)
    (error,) = adapter.ledger.errors
    assert "input-mod-amount" in error


def test_an_amount_beyond_the_slider_is_named_and_calculated_with():
    adapter, desk = rig()
    route(adapter, MSEG1, PITCH, 20.0)
    assert adapter.ledger.errors == [] and adapter.held(SLOT0 + 2) == 12.0
    assert any("the control ends at 12" in line for line in adapter.ledger.lines())


def test_a_route_is_not_set_under_a_held_note():
    adapter, _desk = rig()
    adapter.note_on(60, 100)
    adapter.set_param(SLOT0 + 2, 1.0)
    assert len(adapter.ledger.errors) == 1 and "while something sounds" in adapter.ledger.errors[0]


def test_a_list_that_a_switch_brings_is_worked_after_it():
    adapter, desk = rig()
    adapter.set_param(BEATS, 8)
    adapter.set_param(SYNC, 1)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and (desk.engine[SYNC], desk.engine[BEATS]) == (1.0, 8.0) and raw(desk) == []
    adapter.set_param(TIME, 2.0)  # and back: the time is there with SYNC off only
    adapter.set_param(SYNC, 0)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and (desk.engine[SYNC], desk.engine[TIME]) == (0.0, 2.0) and raw(desk) == []
