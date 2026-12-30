"""The order of the effects on the UI path: its chips are dragged to their places, as a player does.

One number stands for the whole order (parameter fx_order, engine.fx_order_index), and the window has a chip for each
effect. What is dragged is what has to be: one chip where one effect changes its place, so that a change while
something sounds is one change.
"""
from __future__ import annotations

import time
from itertools import combinations
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from .transport import TransportAdapter

COUNT = 8
ORDERS = 40320  # engine.FX_ORDERS: 8!


def order_number(kinds) -> int:
    """The number of an order of the eight effects, as the engine counts them (engine.fx_order_index)."""
    kinds = [int(kind) for kind in kinds]
    if sorted(kinds) != list(range(COUNT)):
        raise ValueError(f"not an order of the eight effects: {kinds}")
    number, orders_of_the_rest = 0, ORDERS
    for place, kind in enumerate(kinds):
        orders_of_the_rest //= len(kinds) - place
        number += sum(1 for later in kinds[place + 1:] if later < kind) * orders_of_the_rest
    return number


def is_order(number: float) -> bool:
    return float(number).is_integer() and 0 <= number < ORDERS


def order_of(number: float) -> list[int]:
    """The order with this number; of a number that names none the fixed one, as the engine plays and the window shows it."""
    if not is_order(number):
        return list(range(COUNT))
    left, rest, orders_of_the_rest, order = list(range(COUNT)), int(number), ORDERS, []
    for place in range(COUNT):
        orders_of_the_rest //= COUNT - place
        pick, rest = divmod(rest, orders_of_the_rest)
        order.append(left.pop(pick))
    return order


def drags(now: list[int], goal: list[int]) -> list[tuple[int, int]]:
    """Which effects are dragged, and to which place among the others, to bring one order to another: the fewest."""
    stay = next(kept for size in range(COUNT, 0, -1) for kept in combinations(now, size)
                if list(kept) == [kind for kind in goal if kind in kept])
    order, moves = list(now), []
    for place, kind in enumerate(goal):
        if kind in stay:
            continue
        order.remove(kind)
        to = order.index(goal[place - 1]) + 1 if place else 0
        order.insert(to, kind)
        moves.append((kind, to))
    return moves


def work(adapter: TransportAdapter, chips: list[str], goal: float, patience_s: float) -> None:
    """Drag the chips (test ids, by the engine's number of the effect) until they stand in the order `goal`."""
    from .transport import NotSet  # which imports this module

    def boxes() -> list[tuple[float, float]]:
        states = adapter._ui_call("the chips of the order", lambda: adapter.client.control_state(chips, reach=True))
        if missing := [chip for chip in chips if states.get(chip) is None]:
            raise NotSet(f"{missing[0]} is not in the page")
        return [(float(states[chip]["left"]), float(states[chip]["width"])) for chip in chips]

    def shown(places: list[tuple[float, float]]) -> list[int]:
        return sorted(range(COUNT), key=lambda kind: places[kind][0])

    places = boxes()
    order = order_of(goal)
    # It stands as it should and the engine has another number: one that names no order. A chip put where it is says it anew.
    for kind, to in drags(shown(places), order) or [(order[0], 0)]:
        left, width = places[kind]
        others = [other for other in shown(places) if other != kind]
        middles = [places[other][0] + places[other][1] / 2 for other in others]
        x = middles[to] - 2.0 if to < len(middles) else middles[-1] + 2.0
        try:
            adapter._ui_call(f"drag of {chips[kind]}", lambda kind=kind, at=(x - left) / width:
                             adapter.client.draw([[0.5, 0.5], [at, 0.5]], testid=chips[kind]))
        except TimeoutError:
            raise
        except Exception as error:  # the harness rejected it (not in the page)
            raise NotSet(str(error)) from error
        others.insert(to, kind)
        deadline = time.monotonic() + patience_s
        while shown(places := boxes()) != others:
            if time.monotonic() >= deadline:
                raise NotSet(f"{chips[kind]} was dragged to place {to + 1} and does not stand there")
            time.sleep(0.02)
