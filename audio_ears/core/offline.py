"""The checks of a suite without a sound card: each take rendered by the built plugin, block by block, as fast as the
machine runs (clap_host.py). For what is a property of the calculation, aliasing for one, and not of a running engine: no
take can be disturbed, and nothing waits for the time it lasts.

A take begins with a new instance of the plugin, given all values that were set since the reset. It leaves the
recording where a live one lies, so that a suite judges both the same way.
"""
from __future__ import annotations

from collections.abc import Callable

import numpy as np

OUTPUT_STAGE = 271  # off in a plugin, always on in the standalone engine


class OfflineRig:
    """What a check plays, as `checks.Rig` offers it: values, and takes of notes at their times."""

    def __init__(self, library, rate: int | None = None):
        from .capture import SAMPLE_RATE
        self.library, self.rate = library, rate or SAMPLE_RATE
        self.test = ""
        self.reset()

    def reset(self) -> None:
        self.values: dict[int, float] = {OUTPUT_STAGE: 1.0}
        self._now, self._played = 0.0, None

    def set(self, param_id: int, value: float) -> None:
        if self._played is not None:
            raise ValueError("a value that moves in a take is not rendered here")
        self.values[int(param_id)] = float(value)

    def settle(self, seconds: float = 0.05) -> None:
        """Nothing to wait for: every take begins with its values in place."""

    def at(self, started: float, offset_s: float) -> None:
        self._now = started + offset_s

    def note_on(self, note: int, velocity: int = 100) -> None:
        if self._played is None:
            raise ValueError("a note outside a take")
        self._played.append([int(note), self._now, None, velocity])

    def note_off(self, note: int) -> None:
        for played in self._played or []:  # after the take there is nothing left that sounds
            if played[0] == note and played[2] is None:
                played[2] = self._now

    def record(self, name: str, seconds: float, during: Callable[[float], None] | None = None, *,
               from_onset: bool = False) -> None:
        """`from_onset` is said to `checks.Rig`: no note is late here."""
        from .capture import WAV_DIR
        self._now, self._played = 0.0, []
        try:
            if during is not None:
                during(0.0)
            played = self._played
        finally:
            self._played = None
        velocities = {velocity for *_, velocity in played}
        if len(velocities) > 1:
            raise ValueError(f"{name}: notes of one velocity to a take, not {sorted(velocities)}")
        with self.library.plugin() as plugin:
            plugin.activate(self.rate)
            take = plugin.render([(note, on, seconds + 1.0 if off is None else off) for note, on, off, _ in played], seconds,
                                 max(velocities, default=0) / 127.0, params=self.values)
        WAV_DIR.mkdir(parents=True, exist_ok=True)
        np.asarray(take[:, :2], dtype=np.float32).tofile(WAV_DIR / f"{name}.f32raw")


def run_offline(clap: str, checks, prepare: Callable | None = None, only: set[str] | None = None) -> list[dict]:
    """The checks (those named in `only`, or all) played and judged through the plugin at `clap`."""
    from .checks import Takes, _judged
    from .clap_host import Library
    results = []
    with Library(clap) as library:
        print(f"  the plugin: {library.build_info()}", flush=True)
        rig = OfflineRig(library)
        for check in checks:
            if only and check.name not in only:
                continue
            rig.reset()
            rig.test = check.name
            if prepare is not None:
                prepare(rig)
            check.play(rig)
            result = _judged(check, Takes("internal"))
            print(f"  {check.name}: {result['objective_score']:g}  {result['detail']}", flush=True)
            results.append(result)
    return results
