"""The controls the suites had no hand for: the chips of the effects' order, and the fields of the chosen EQ band."""
import itertools
import random

import pytest

from audio_ears.core import fx_order, transport
from audio_ears.core.fixtures import load_fixture
from audio_ears.core.transport import TransportAdapter
from audio_ears.tests.ui_desk import Desk

ORDER = 264
BANDS = 8


@pytest.fixture(autouse=True)
def quick(monkeypatch):
    monkeypatch.setattr(transport, "READ_BACK_S", 0.0)
    monkeypatch.setattr(transport, "UI_FOLLOWS_S", 0.01)


def rig(page, values):
    desk = Desk(page, values)
    adapter = TransportAdapter(desk.send, client=desk, fixture=load_fixture(), read_layer=desk.read, arrivals=desk,
                               defaults=lambda: desk.defaults, machine=desk.machine)
    adapter._ui_layer = 0
    return adapter, desk


def chips(value=0.0):
    names = load_fixture()["ui_order"][ORDER]["chips"]
    page = {name: {"param": ORDER, "kind": "chip", "effect": effect} for effect, name in enumerate(names)}
    return rig({"strip-fx-order": {"param": ORDER, "kind": "surface"}, **page}, {ORDER: value})


def test_a_number_and_its_order():
    assert fx_order.order_of(0) == list(range(8)) and fx_order.order_of(fx_order.ORDERS - 1) == list(range(8))[::-1]
    for number in random.Random(1).sample(range(fx_order.ORDERS), 200):
        assert fx_order.order_number(fx_order.order_of(number)) == number


def test_the_drags_bring_any_order_to_any_other_and_one_moved_effect_is_one_drag():
    pick = random.Random(2)
    for _ in range(300):
        now, goal = (pick.sample(range(8), 8) for _ in range(2))
        order = list(now)
        for kind, to in fx_order.drags(now, goal):
            order.remove(kind)
            order.insert(to, kind)
        assert order == goal
    start = list(range(8))
    for kind, to in itertools.product(range(8), range(8)):
        goal = [other for other in start if other != kind]
        goal.insert(to, kind)
        assert len(fx_order.drags(start, goal)) == (0 if to == kind else 1)


def test_the_order_is_set_by_dragging_its_chips():
    adapter, desk = chips()
    goal = fx_order.order_number((0, 6, 2, 3, 4, 5, 1, 7))  # the reverb in front of the distortion
    adapter.set_param(ORDER, goal)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and desk.engine[ORDER] == goal
    assert sorted(testid for testid, _points in desk.drags) == ["chip-fx-order-distortion", "chip-fx-order-reverb"]


def test_an_order_that_stands_is_proved_by_another():
    adapter, desk = chips()
    adapter.set_param(ORDER, 0)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and desk.engine[ORDER] == 0.0 and len(desk.drags) == 2


def test_a_chip_that_does_not_move_is_an_error():
    adapter, desk = chips()
    desk.draw = lambda points, *, testid=None: {"ok": True}
    adapter.set_param(ORDER, 1)
    adapter.flush_ui()
    assert len(adapter.ledger.errors) == 1 and "does not stand there" in adapter.ledger.errors[0]


def test_the_number_of_no_order_is_named_and_goes_past_the_chips():
    adapter, desk = chips()
    adapter.set_param(ORDER, 50000)
    adapter.flush_ui()
    assert desk.engine[ORDER] == 50000 and desk.drags == [] and adapter.ledger.errors == []
    assert adapter.ledger.counts()[0] == 0


def test_after_the_number_of_no_order_the_fixed_one_can_be_set():
    adapter, desk = chips(50000.0)
    adapter.set_param(ORDER, 0)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and desk.engine[ORDER] == 0.0 and len(desk.drags) == 1


def test_each_band_of_the_eq_is_set_by_the_fields_after_it_is_chosen():
    window = load_fixture()["ui_window"]
    limits = {"freq": (20.0, 20000.0, 0.1), "q": (0.3, 10.0, 0.001)}
    page = {f"field-eq-{name}": [{"param": base + band, "kind": "knob", "min": low, "max": high, "step": step, "tab": f"radio-eq-band-{band + 1}"}
                                 for band in range(BANDS)]
            for name, base in (("freq", 662), ("q", 670)) for low, high, step in [limits[name]]}
    adapter, desk = rig(page, {number: 1.0 for number in range(662, 678)})
    asked = {662 + band: 100.0 * (band + 1) for band in range(BANDS)} | {670 + band: 0.5 + band / 4 for band in range(BANDS)}
    for number, value in asked.items():
        assert window[number]["via"] == [f"radio-eq-band-{(number - 662) % BANDS + 1}"]
        adapter.set_param(number, value)
    adapter.flush_ui()
    assert adapter.ledger.errors == [] and desk.engine == pytest.approx(asked)


def test_a_ride_of_a_band_turns_its_field_and_the_quiet_tries_its_point():
    """The ride of the suite eq: 160 steps in 4 s. A point that is dragged takes half a second for one."""
    band, number = 3, 91
    page = {f"handle-eq-band-{band + 1}": {"param": number, "kind": "point", "unit": -6.0, "height": 12.0, "at_rest": 12.0},
            "field-eq-gain": [{"param": number, "kind": "knob", "min": -12.0, "max": 12.0, "step": 0.01, "tab": f"radio-eq-band-{band + 1}"}]}
    adapter, desk = rig(page, {number: 0.0})
    adapter.set_param(number, 12.0)
    adapter.flush_ui()
    assert desk.drags, desk.log  # in the quiet: the point
    desk.log.clear()
    desk.drags.clear()
    adapter.ws_send('{"cmd": "record", "val": 60.0, "id_str": "ride"}')
    steps = [12.0 - 0.15 * step for step in range(161)]
    for value in steps:
        adapter.set_param(number, value)
    assert not desk.drags
    assert [entry[3] for entry in desk.log if entry[:3] == ("ui", "set_param", number)] == pytest.approx(steps)
    assert desk.engine[number] == pytest.approx(steps[-1]) and adapter.ledger.errors == []
