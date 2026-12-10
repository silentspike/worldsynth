"""The modulation matrix on the UI path: a route is set as a player sets it, and read back from the engine.

A route has three parameters (source, destination, amount), and the window has no control for one of them alone: a
click on the cell of a source and a destination makes the route in the lowest free slot, a click on the cell of a
route opens its amount and the button that takes it out. So what a suite asks of a slot is collected, and worked as
one when the controls catch up (TransportAdapter.flush_ui). Which cell stands for which route is in the table the
walk of the window made (data/ui_controls.json, the `cells` of the first slot's source).
"""
from __future__ import annotations

from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from .transport import TransportAdapter

BASE, STRIDE, SLOTS = 220, 3, 8
NUMBERS = range(BASE, BASE + STRIDE * SLOTS)
SOURCE, TARGET, AMOUNT = 0, 1, 2

VIEW = "tab-lfo-matrix"  # the grid gives way to the canvas of the drawn LFO while that tab is open
SLIDER, DELETE = "input-mod-amount", "btn-mod-delete"
SILENT = 1e-3  # a slot with less than this has no route in the window, and none in the engine


def key_of(source: float, target: float) -> str:
    return f"{source:g} {target:g}"


def _numbers(slot: int) -> tuple[int, int, int]:
    return BASE + slot * STRIDE, BASE + slot * STRIDE + 1, BASE + slot * STRIDE + 2


def _route(held: dict[int, float], slot: int) -> tuple[float, float, float]:
    source, target, amount = (held.get(number, 0.0) for number in _numbers(slot))
    return source, target, amount


def _is_on(route: tuple[float, float, float]) -> bool:
    return abs(route[AMOUNT]) > SILENT


def work(adapter: TransportAdapter, layer: int, asked: dict[int, dict[int, float]]) -> None:
    """Bring the slots of a layer to what was asked of them. `asked`: slot → {SOURCE, TARGET or AMOUNT: value}."""
    from .transport import LAYER_STRIDE, NotSet  # which imports this module
    cells = adapter.fixture.get("ui_window", {}).get(BASE, {}).get("cells", {})
    held = adapter._read_layer(layer)
    goals = {}
    for slot, fields in sorted(asked.items()):
        now = _route(held, slot)
        goals[slot] = tuple(fields.get(field, now[field]) for field in (SOURCE, TARGET, AMOUNT))
    failed: dict[int, str] = {}
    shown = False

    def show() -> None:
        nonlocal shown
        if not shown:
            adapter._click(VIEW)
            adapter._shown = (VIEW,)
            shown = True

    def cell_of(route: tuple[float, float, float]) -> str:
        cell = cells.get(key_of(route[SOURCE], route[TARGET]))
        if cell is None:
            raise NotSet(f"the window has no cell for source {route[SOURCE]:g} to destination {route[TARGET]:g}")
        return cell

    def same(route: tuple, goal: tuple) -> bool:
        return route[:2] == goal[:2]

    def exact(route: tuple, goal: tuple) -> bool:
        return same(route, goal) and abs(route[AMOUNT] - goal[AMOUNT]) <= 1e-6 * max(1.0, abs(goal[AMOUNT]))

    def proved(slot: int, goal: tuple) -> bool:
        return (layer, slot, cells.get(key_of(goal[SOURCE], goal[TARGET]))) in adapter._routes_proved

    def take_out(slot: int) -> None:
        now = _route(adapter._read_layer(layer), slot)
        show()
        adapter._click(cell_of(now))
        adapter._click(DELETE)
        now = _route(adapter._read_until(layer, lambda held: not _is_on(_route(held, slot))), slot)
        if _is_on(now):
            raise NotSet(f"{DELETE} left an amount of {now[AMOUNT]:g}")

    def put_in(slot: int, goal: tuple) -> None:
        cell, before = cell_of(goal), adapter._read_layer(layer)
        free = next((other for other in range(SLOTS) if not _is_on(_route(before, other))), None)
        if free != slot:
            raise NotSet(f"the window gives a new route the lowest free slot, {free}, not {slot}")
        twin = next((other for other in range(SLOTS) if _is_on(_route(before, other)) and same(_route(before, other), goal)), None)
        if twin is not None:
            raise NotSet(f"the window has one route for {cell}, and slot {twin} holds it")
        show()
        adapter._click(cell)
        made = _route(adapter._read_until(layer, lambda held: _is_on(_route(held, slot)) and same(_route(held, slot), goal)), slot)
        if not (_is_on(made) and same(made, goal)):
            raise NotSet(f"{cell} made {made}, not a route from {goal[SOURCE]:g} to {goal[TARGET]:g}")

    def turn(slot: int, goal: tuple) -> None:
        show()
        adapter._click(cell_of(goal))  # opens the amount of the route that is there
        state = adapter._ui_call("the amount of a route", lambda: adapter.client.control_state([SLIDER], reach=True)).get(SLIDER)
        if state is None:
            raise NotSet(f"a click on {cell_of(goal)} does not show {SLIDER}")
        low, high, step = float(state["min"]), float(state["max"]), float(state.get("step") or 0.0)
        reach = min(high, max(low, goal[AMOUNT]))
        near = 0.5 * step + 1e-6 * max(1.0, abs(reach))
        if abs(reach - goal[AMOUNT]) > near:
            adapter.ledger.beyond(adapter.name_of(layer * LAYER_STRIDE + _numbers(slot)[AMOUNT]),
                                  f"{goal[AMOUNT]:g}, the control ends at {reach:g}")
        rejected = adapter._batch([{"action": "set_knob", "testid": SLIDER, "value": goal[AMOUNT], "instant": True}])
        if rejected:
            raise NotSet(f"{SLIDER} rejected it: {', '.join(rejected.values())}")
        now = _route(adapter._read_until(
            layer, lambda held: same(_route(held, slot), goal) and abs(_route(held, slot)[AMOUNT] - reach) <= near), slot)
        if not same(now, goal) or abs(now[AMOUNT] - reach) > near:
            raise NotSet(f"{SLIDER}: asked for {reach:g}, the engine holds {now}")

    def attempt(slot: int, what) -> None:
        try:
            what()
        except NotSet as error:
            failed[slot] = str(error)

    # What goes out first makes room: a new route takes the lowest free slot.
    for slot, goal in goals.items():
        now = _route(held, slot)
        # What the engine holds already proves nothing: it goes out and comes in again, once in a run.
        if _is_on(now) and not (_is_on(goal) and same(now, goal) and proved(slot, goal)):
            attempt(slot, lambda slot=slot: take_out(slot))
    for slot, goal in goals.items():
        if slot in failed or not _is_on(goal):
            continue
        if not _is_on(_route(adapter._read_layer(layer), slot)):
            attempt(slot, lambda slot=slot, goal=goal: put_in(slot, goal))
        if slot not in failed and exact(_route(adapter._read_layer(layer), slot), goal) and AMOUNT in asked[slot] and not proved(slot, goal):
            # The route came with this amount: the slider has to bring another first, or nothing is known of it.
            half = goal[AMOUNT] / 2 if abs(goal[AMOUNT]) > 4 * SILENT else 2 * goal[AMOUNT]
            attempt(slot, lambda slot=slot, goal=goal, half=half: turn(slot, (goal[SOURCE], goal[TARGET], half)))
        if slot not in failed and not exact(_route(adapter._read_layer(layer), slot), goal):
            attempt(slot, lambda slot=slot, goal=goal: turn(slot, goal))

    after = adapter._read_layer(layer)
    mine = {number for slot in goals for number in _numbers(slot)}
    others = [number for number, value in after.items() if number not in mine and value != held.get(number)]
    for slot, goal in goals.items():
        names = [adapter.name_of(layer * LAYER_STRIDE + number) for number in _numbers(slot)]
        for field in asked[slot]:
            number = _numbers(slot)[field]
            adapter._values[layer * LAYER_STRIDE + number] = after.get(number, 0.0)
        if slot in failed:
            adapter.ledger.fail(names[AMOUNT], f"{names[AMOUNT]}: slot {slot}: {failed[slot]}")
        elif _is_on(goal) or _is_on(_route(held, slot)):
            for field in asked[slot]:
                adapter.ledger.through_ui(names[field])
            off = after.get(_numbers(slot)[AMOUNT], 0.0)
            if _is_on(goal) and abs(off - goal[AMOUNT]) > 1e-6 * max(1.0, abs(goal[AMOUNT])):
                adapter.ledger.rounded(names[AMOUNT], f"{goal[AMOUNT]:g} asked for, {off:g} held")
            if _is_on(goal) and not others:
                adapter._routes_proved.add((layer, slot, cells.get(key_of(goal[SOURCE], goal[TARGET]))))
        else:
            adapter.ledger.stood(names[AMOUNT], "the slot had no route, and is to have none")
    for number in others:
        name = adapter.name_of(layer * LAYER_STRIDE + number)
        adapter.ledger.fail(name, f"{name}: moved from {held.get(number)} to {after[number]:g} by a route of the matrix")
