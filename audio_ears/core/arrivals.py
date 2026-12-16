"""What the engine was told while something played, value by value, with the time it was heard of.

The engine tells every other client each 50 ms what one client set
(`ParamEchoes`, src/io/ws_server.zig). A connection that only listens thus
hears the way of a control the window moves: that the last value stands at
the end does not say that it was led there.
"""
from __future__ import annotations

import json
import threading
import time
from collections.abc import Callable, Sequence

# How long the window may stand still on a course before the recording says nothing about the engine.
COURSE_GAP_S = 0.25


class Arrivals:
    """Listens from `start()` on; `of(param_id)` is what came, [(time.monotonic(), value)]."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._came: dict[int, list[tuple[float, float]]] = {}
        self._socket = None

    @property
    def alive(self) -> bool:
        return self._socket is not None

    def start(self) -> None:
        if self.alive:
            return
        from .ws import ws_connect
        connection = ws_connect()
        self._socket = connection
        threading.Thread(target=self._listen, args=(connection,), daemon=True).start()

    def _listen(self, connection) -> None:
        from .ws import _read_frame
        try:
            while True:
                frame = _read_frame(connection, 1.0)
                if frame is not None and frame.opcode == 1 and b'"param_values"' in frame.data:
                    self.note(frame.data)
        except (OSError, ValueError):
            self._socket = None

    def note(self, data: bytes) -> None:
        now, message = time.monotonic(), json.loads(data)
        # The whole state is an answer to somebody's question, not a value that was set.
        if message.get("type") != "param_values" or message.get("full"):
            return
        with self._lock:
            for number, value in zip(message.get("ids", []), message.get("values", [])):
                self._came.setdefault(int(number), []).append((now, float(value)))

    def of(self, param_id: int) -> list[tuple[float, float]]:
        with self._lock:
            return list(self._came.get(param_id, []))

    def forget(self) -> None:
        with self._lock:
            self._came.clear()


def behind(sent: Sequence[tuple[float, float]], came: Sequence[tuple[float, float]], before: float | None,
           near: Callable[[float, float], bool], after: Sequence[tuple[float, float]] = ()) -> float | None:
    """The time of the first value of a course that the engine had neither itself nor one sent after it
    COURSE_GAP_S later; None when it kept up all the way. `before`: what it held when the course began.
    `after`: what went to the same control when the recording was over; an engine that has one of these is ahead of the
    course, not behind it."""
    way = [*sent, *after]
    if before is not None and not any(sent[0][0] <= when <= sent[-1][0] + COURSE_GAP_S for when, _value in came):
        # Nothing was heard of it. A short course that ends where it began would look as if it had kept up.
        return next((at for at, value in sent if not near(value, before)), None)
    for i, (at, _value) in enumerate(sent):
        due = at + COURSE_GAP_S
        holds = before
        for when, value in came:
            if when > due:
                break
            if when >= sent[0][0]:
                holds = value
        if holds is None or not any(near(value, holds) for when, value in way[i:] if when <= due):
            return at
    return None


def caught_up(sent: Sequence[tuple[float, float]], came: Sequence[tuple[float, float]], late: float,
              near: Callable[[float, float], bool]) -> float | None:
    """When the engine first had the value that was sent at `late` (what `behind` found), or one sent after it and
    before it came; None when it never did."""
    return next((when for when, value in came
                 if when >= late and any(late <= at <= when and near(goal, value) for at, goal in sent)), None)
