#!/usr/bin/env python3
"""Was the window late in a recording because its machine stood still, or of itself?

  scripts/ui-lateness.py STALLS LOG [LOG ...]

A suite that runs on another machine than the window repeats a recording in
which the window was late, and cannot tell why it was. Its log has every such
time ("WINDOW LATE take begin end what"), by the clock of the window's
machine. STALLS is what watched that machine as long as the window was open:
"# PROCESSORS …" and then "processor begin seconds" for each sleeper that
woke late, `begin` in seconds since 1970.

A time is excused when, without the stalls of the whole machine in it, the
window would not have counted as late (COURSE_GAP_S): a short stall does not
excuse a long wait. Ends 0 when every time is excused (or there is none), 1
when the window was late of itself: that is a finding about the window,
whatever the suite scored. 2: nobody watched.
"""
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from audio_ears.core.arrivals import COURSE_GAP_S  # noqa: E402
from audio_ears.core.machine import stalls  # noqa: E402

LATE = re.compile(r"WINDOW LATE (\S+) ([\d.]+) ([\d.]+) (.*)")


def read_stalls(text: str) -> list[tuple[float, float]]:
    """The times every processor was late at once."""
    head, *lines = text.splitlines()
    processors = head.split()[1]
    late: dict[int, list[tuple[float, float]]] = {}
    for line in lines:
        processor, begin, seconds = line.split()
        late.setdefault(int(processor), []).append((float(begin), float(begin) + float(seconds)))
    return stalls(late, int(processors))


def judge(stood: list[tuple[float, float]], logs: str) -> tuple[int, list[str]]:
    findings, says = 0, []
    for take, begin, end, what in dict.fromkeys(LATE.findall(logs)):
        since, until = float(begin), float(end)
        still = sum(max(0.0, min(b, until) - max(a, since)) for a, b in stood)
        own = until - since - still
        excused = still > 0 and own <= COURSE_GAP_S
        findings += not excused
        says.append(f"{take}: {what}: its machine stood still for {still:.2f} s of it, {own:.2f} s are the window's own"
                    f"{'' if excused else ': FINDING'}")
    return int(findings > 0), says


def main() -> int:
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    try:
        stood = read_stalls(Path(sys.argv[1]).read_text())
    except (OSError, ValueError, IndexError) as error:
        print(f"no watch of the machine: {error}")
        return 2
    code, says = judge(stood, "\n".join(Path(log).read_text(errors="replace") for log in sys.argv[2:]))
    print("\n".join(says) or "the window was never late in a recording")
    print(f"{len(says)} times late, {len(stood)} stalls of its machine")
    return code


if __name__ == "__main__":
    sys.exit(main())
