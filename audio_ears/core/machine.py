"""Whether the machine itself ran while something was recorded through the window.

A virtual machine may be given less time than it asks for, or none at all for
seconds. A window that stood still then says nothing about the engine or the
window. A child process watches: a sleeper on every processor says when it
woke late, and /proc/stat how much time the host took (steal).
"""
from __future__ import annotations

import atexit
import subprocess
import sys
import threading
import time

from .arrivals import COURSE_GAP_S

# More than this share of the processors' time taken by the host during a recording: it is no measurement.
STEAL_MAX = 0.05
# All processors late at once for longer than this: the machine stood still.
STALL_S = 0.1
# How long the verdict waits for the sample that closes a recording, and for every sleeper to have been awake since.
CLOSES_S = 2.0

# Runs on its own (python -I -S), so that nothing the suites compute holds it up.
_WATCH = """
import os, time
cpus, main = sorted(os.sched_getaffinity(0)), os.getpid()
def say(line): os.write(1, (line + "\\n").encode())
say(f"cpus {len(cpus)}")
for cpu in cpus:
    if os.fork() == 0:
        os.sched_setaffinity(0, {cpu})
        told, woke = 0.0, time.monotonic()
        while os.getppid() == main:
            due = woke + 0.02  # from waking to waking: a second look at the clock hid what held it up in between
            time.sleep(0.02)
            woke = time.monotonic()
            if woke - due > LATE: say(f"late {cpu} {due:.4f} {woke:.4f}")
            if woke - told > 0.1:
                say(f"awake {cpu} {woke:.4f}")
                told = woke
        os._exit(0)
above = os.getppid()
while os.getppid() == above:
    with open("/proc/stat") as stat: spent = [int(n) for n in stat.readline().split()[1:9]]
    say(f"stat {time.monotonic():.4f} {spent[7] if len(spent) > 7 else 0} {sum(spent)}")
    time.sleep(0.1)
"""


def stalls(late: dict[int, list[tuple[float, float]]], cpus: int, longer: float = STALL_S) -> list[tuple[float, float]]:
    """The times in which every processor was late at once, each longer than `longer` seconds."""
    if cpus < 1 or len(late) < cpus:
        return []
    first, *others = late.values()
    common = list(first)
    for gaps in others:
        common = [(max(a, c), min(b, d)) for a, b in common for c, d in gaps if min(b, d) - max(a, c) > longer]
    return [(a, b) for a, b in common if b - a > longer]


def own_lateness(begin: float, end: float, stood: list[tuple[float, float]]) -> tuple[float, bool]:
    """Of a time the window was late: how long its machine stood still in it, and whether that excuses the window. It
    does when, without the stalls, the window would not have counted as late: a short stall does not excuse a long wait."""
    still = sum(max(0.0, min(b, end) - max(a, begin)) for a, b in stood)
    return still, still > 0 and end - begin - still <= COURSE_GAP_S


class Machine:
    """Watches from `start()` on; `verdict(start, end)` is why a recording is no measurement, or None."""

    def __init__(self, command: list[str] | None = None) -> None:
        self._command = command or [sys.executable, "-I", "-S", "-c", _WATCH.replace("LATE", repr(STALL_S))]
        self._child: subprocess.Popen | None = None
        self._news = threading.Condition()
        self._cpus = 0
        self._late: dict[int, list[tuple[float, float]]] = {}
        self._awake: dict[int, float] = {}  # when each sleeper was last known to be: what held it up before, it has said
        self._spent: list[tuple[float, int, int]] = []  # (time.monotonic(), steal, all), in ticks of all processors

    def start(self) -> None:
        """Comes back with the first sample: what is recorded next is watched from its beginning."""
        if self._child is not None and self._child.poll() is None:
            return
        self._child = subprocess.Popen(self._command, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        atexit.register(self._child.kill)
        threading.Thread(target=self._listen, args=(self._child,), daemon=True).start()
        self._until(lambda: bool(self._spent) and self._all_heard())

    def _listen(self, child: subprocess.Popen) -> None:
        for line in child.stdout:
            self.note(line)

    def note(self, line: str) -> None:
        what, *numbers = line.split()
        with self._news:
            if what == "cpus":
                self._cpus = int(numbers[0])
            elif what == "late":
                self._late.setdefault(int(numbers[0]), []).append((float(numbers[1]), float(numbers[2])))
            elif what == "awake":
                self._awake[int(numbers[0])] = float(numbers[1])
            elif what == "stat":
                self._spent.append((float(numbers[0]), int(numbers[1]), int(numbers[2])))
            self._news.notify_all()

    def _all_heard(self) -> bool:
        return 0 < self._cpus <= len(self._awake)

    def _until(self, came) -> bool:
        with self._news:
            return self._news.wait_for(came, timeout=CLOSES_S)

    def excuses(self, begin: float, end: float) -> bool:
        """Whether the machine is why a window on it was late then; nobody's watch excuses nothing."""
        self._until(lambda: self._all_heard() and min(self._awake.values()) >= end)
        with self._news:
            return own_lateness(begin, end, self._stood(begin, end))[1] or self._taken(begin, end) > STEAL_MAX

    def _stood(self, start: float, end: float) -> list[tuple[float, float]]:
        # One that has not been heard since is held up still, as far as anybody knows.
        late = {cpu: self._late.get(cpu, []) + ([(last, end)] if last < end else []) for cpu, last in self._awake.items()}
        return [(a, b) for a, b in stalls(late, self._cpus) if a < end and b > start]

    def _taken(self, start: float, end: float) -> float:
        """The share of the processors' time that the host took, from the sample before `start` to the one after `end`."""
        before = [sample for sample in self._spent if sample[0] <= start]
        after = [sample for sample in self._spent if sample[0] >= end]
        if not before or not after:
            return 0.0
        (_, stolen, spent), (_, stolen_then, spent_then) = before[-1], after[0]
        return (stolen_then - stolen) / max(1, spent_then - spent)

    def verdict(self, start: float, end: float) -> str | None:
        """`start`, `end`: time.monotonic()."""
        if not self._until(lambda: self._spent and self._spent[-1][0] >= end):
            return "the machine was not watched to its end"
        # A sleeper says that it was held up when it runs again. On a busy machine that took longer than any pause that
        # was waited here, and a stall at the end of a recording passed for none.
        self._until(lambda: self._all_heard() and min(self._awake.values()) >= end)
        with self._news:
            if self._spent[0][0] > start or not self._all_heard():
                return "the machine was not watched from its beginning"
            still, share = self._stood(start, end), self._taken(start, end)
        if still:
            return f"the machine stood still for {max(b - a for a, b in still):.2f} s"
        if share > STEAL_MAX:
            return f"the host took {share:.0%} of the processors' time"
        return None
