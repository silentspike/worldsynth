"""What of a run went through the controls of the UI, and what only past them.

On the UI path a value goes to the control a player would turn, and to
nothing else, and is then read back from the engine (core/transport.py). Every value used to go
straight to the engine as well, so a control wired to the wrong parameter
changed nothing in any suite: its test measured the direct value and passed.

Whoever sets something enters it here under a key (the name of a parameter,
or what a command does: "tuning", "freeze"):

    ledger.through_ui("filter_cutoff")                  set by its control, read back from the engine
    ledger.only_direct("sub_level", "no control ...")   sent past the controls, and why
    ledger.stood("osc1_warp1_amount", "shown with ...")  held its value before, and its control is not shown: no evidence
    ledger.unproved("filter_cutoff", "...", takes)        moved in these takes only: held its value, its control was not tried alone
    ledger.beyond("osc1_level", "1.2, the knob ends at 1")  the control cannot reach what the test asked for
    ledger.rounded("osc1_level", "0.333 asked for, 0.33 held")  the steps of the control leave it off
    ledger.fail("filter_cutoff", "knob-...: ...")       the control did not set it
    ledger.course("filter_cutoff", 40, 38)              moved during a recording: values sent, and heard of in the engine
    ledger.invalid(run_id, "...")                       the window stood still meanwhile: to be recorded again
    ledger.window_late(run_id, 1.5, 2.0, "...")         the window stood still or was behind then, by its machine's clock
    ledger.repeated(3, "...")                           a suite runs again, for recordings that are no measurement
    ledger.not_measured(["Sweep"], "...")               spoilt in each run by the machine: neither passed nor failed

A failure stands until the same key is set through its control or the synth
is reset. The takes recorded meanwhile carry it, and `charge` gives the
tests that are judged on those takes 0 on the UI path. It also writes to each
test what was held off its value (`ui_rounded`), what went past the controls
(`ui_direct`) and what no control proved (`ui_not_proved`): that part of the
test is not the UI path.
"""
from __future__ import annotations

from collections.abc import Callable, Iterable


class UiLedger:
    def __init__(self) -> None:
        self._through: dict[str, int] = {}
        self._direct: dict[str, str] = {}
        self._stood: dict[str, str] = {}
        self._beyond: dict[str, str] = {}
        self._standing: dict[str, str] = {}
        self._failed: dict[str, str] = {}
        self._takes: dict[str, list[str]] = {}
        self._rounded: dict[str, str] = {}
        self._off: dict[str, str] = {}  # what is held off its value now
        self._past: dict[str, None] = {}  # what went past the controls since the last reset
        self._idle: dict[str, str] = {}  # what holds its value now without its control
        self._unproved: dict[str, dict[str, str]] = {}  # recording → what its controls moved without being tried alone
        self._take_notes: dict[str, tuple[dict, dict, dict]] = {}
        self._courses: dict[str, list[tuple[int, int]]] = {}
        self._invalid: dict[str, str] = {}
        self.late: list[tuple[str, float, float, str]] = []  # every time the window was late in a recording
        self.unjudged = 0  # how many of them on another machine, whose stalls nobody here knows
        self.repeats: list[str] = []  # why a suite ran again, once for each time
        self.suite = ""  # the one that runs now, in a run of several
        self.unmeasured: dict[tuple[str, str], str] = {}  # (suite, test) → why it has no result; "all": the whole suite
        self.errors: list[str] = []  # every failure of the run, in order

    # ── entries ──────────────────────────────────────────────────────

    def through_ui(self, key: str) -> None:
        self._through[key] = self._through.get(key, 0) + 1
        self._standing.pop(key, None)
        self._off.pop(key, None)
        self._idle.pop(key, None)

    def only_direct(self, key: str, why: str) -> None:
        self._direct.setdefault(key, why)
        self._past[key] = None

    def stood(self, key: str, why: str) -> None:
        self._stood.setdefault(key, why)
        self._idle[key] = why

    def unproved(self, key: str, why: str, takes: Iterable[str]) -> None:
        self._stood.setdefault(key, why)
        for take in takes:
            self._unproved.setdefault(take, {}).setdefault(key, why)  # the first reason is the nearest

    def beyond(self, key: str, what: str) -> None:
        self._beyond[key] = what

    def rounded(self, key: str, what: str) -> None:
        self._rounded[key] = what
        self._off[key] = what

    def fail(self, key: str, message: str, takes: Iterable[str] = (), moved: str | None = None) -> None:
        """`takes`: the recordings the value was moved in, when its control was tried only after them. `moved`: what
        the control of `key` moved beside its own."""
        self.errors.append(message)
        self._failed[key] = message
        self._standing[key] = message
        if moved is not None:
            self._standing[moved] = message
        for take in takes:
            self._carry(take, message)
        print(f"  [ui-path] FAIL {message}", flush=True)

    def course(self, key: str, sent: int, came: int) -> None:
        self._courses.setdefault(key, []).append((sent, came))

    def invalid(self, run_id: str, message: str) -> None:
        self._invalid.setdefault(run_id, message)

    def take_invalid(self) -> dict[str, str]:
        """The recordings to be made again, with the reason; asked for once."""
        invalid, self._invalid = self._invalid, {}
        return invalid

    def window_late(self, run_id: str, begin: float, end: float, what: str, judged: bool = True) -> None:
        self.late.append((run_id, begin, end, what))
        self.unjudged += not judged

    def repeated(self, recordings: int, why: str, red: Iterable[str] = ()) -> None:
        red = ", ".join(red)
        self.repeats.append(f"{recordings} recordings, the first {why}" + (f" (failed in that run and judged anew: {red})" if red else ""))

    def not_measured(self, tests: Iterable[str], why: str) -> None:
        self.unmeasured.update({(self.suite, test or "all"): why for test in tests} or {(self.suite, "all"): why})

    def why_unmeasured(self, result: dict) -> str | None:
        """Why this result is none; None when it is one. Two suites may name a test alike: it goes by the suite, too."""
        suite = str(result.get("suite") or self.suite)
        return self.unmeasured.get((suite, str(result.get("judges") or result.get("name"))), self.unmeasured.get((suite, "all")))

    def without_result(self) -> dict[str, str]:
        """"suite: test" → why, for what a reader is told."""
        return dict(sorted((f"{suite}: {test}" if suite else test, why) for (suite, test), why in self.unmeasured.items()))

    def reset(self) -> None:
        """The synth is at its defaults again: what failed before is no longer in what is recorded next."""
        self._standing.clear()
        self._off.clear()
        self._idle.clear()
        self._past.clear()

    def take(self, run_id: str) -> None:
        """A recording begins."""
        for message in self._standing.values():
            self._carry(run_id, message)
        self._take_notes[run_id] = (dict(self._off), dict(self._past), dict(self._idle))

    def _carry(self, run_id: str, message: str) -> None:
        carried = self._takes.setdefault(run_id, [])
        if message not in carried:
            carried.append(message)

    # ── what came of it ──────────────────────────────────────────────

    def counts(self) -> tuple[int, int]:
        """(set through the UI and read back, only sent past it)."""
        return len(self._through_only()), len(self.direct())

    def _through_only(self) -> list[str]:
        return [key for key in self._through if key not in self._failed]

    def direct(self) -> dict[str, str]:
        """What no control ever set in this run, with the reason. What failed is counted as failed."""
        return {key: why for key, why in self._direct.items() if key not in self._through and key not in self._failed}

    @staticmethod
    def takes_of(test: str, recordings: dict[str, list[str]], run_id_of: Callable[[str], str | None]) -> dict[str, str]:
        """The recordings a test is judged on, each with its take; one without an entry is named like its recording."""
        return {name: run_id for recording in recordings.get(test, [test]) for name in (recording, f"ui_{recording}")
                if (run_id := run_id_of(name))}

    def charge(self, results: Iterable[dict], recordings: dict[str, list[str]], run_id_of: Callable[[str], str | None]) -> int:
        """Give 0 on the UI path to every test judged on a take that carries a failure; how many those are."""
        charged = 0
        for result in results:
            messages: list[str] = []
            off: dict[str, str] = {}
            past: dict[str, None] = {}
            idle: dict[str, str] = {}
            for run_id in self.takes_of(str(result.get("name")), recordings, run_id_of).values():
                messages += [m for m in self._takes.get(run_id, []) if m not in messages]
                notes = self._take_notes.get(run_id, ({}, {}, {}))
                off.update(notes[0])
                past.update(notes[1])
                idle.update(notes[2])
                # Tried alone in another part of the run, it is proved for this one too.
                idle.update({key: why for key, why in self._unproved.get(run_id, {}).items() if key not in self._through})
            if (why := self.why_unmeasured(result)) is not None:
                result["ui_not_measured"] = why
            if off:
                result["ui_rounded"] = [f"{key}: {what}" for key, what in sorted(off.items())]
            if past:
                result["ui_direct"] = sorted(past)
            if idle:
                result["ui_not_proved"] = [f"{key}: {why}" for key, why in sorted(idle.items())]
            if not messages:
                continue
            charged += 1
            measured = result.get("ui_detail") or result.get("detail") or ""
            result["ui_score"] = 0.0
            result["ui_passed"] = False
            result["ui_detail"] = f"not set by its control: {'; '.join(messages)}" + (f" | measured: {measured}" if measured else "")
        return charged

    def lines(self) -> list[str]:
        """The closing lines of a run; none when nothing went to the UI."""
        through, direct = self.counts()
        if not (through or direct or self.errors or self._stood or self.repeats or self.late or self.unmeasured):
            return []
        lines = [f"{through} through the UI and read back, {direct} only directly, {len(self._failed)} not set by their control"]
        by_reason: dict[str, list[str]] = {}
        for key, why in self.direct().items():
            by_reason.setdefault(why, []).append(key)
        lines += [f"only directly ({why}): {', '.join(sorted(keys))}" for why, keys in by_reason.items()]
        by_choice: dict[str, list[str]] = {}
        for key, why in self._stood.items():
            if key not in self._through and key not in self._failed:
                by_choice.setdefault(why, []).append(key)
        lines += [f"held its value, its control not proved ({why}): {', '.join(sorted(keys))}"
                  for why, keys in by_choice.items()]
        lines += [f"held off its value by the steps of its control: {key} {what}" for key, what in sorted(self._rounded.items())]
        for key, courses in sorted(self._courses.items()):
            led = [(sent, came) for sent, came in courses if sent > 1]
            if led:
                fewest = min(led, key=lambda course: course[1] / course[0])
                lines.append(f"led during a recording: {key}, {len(led)} courses, the fewest values on the way "
                             f"{fewest[1]} of {fewest[0]} (the engine tells every 50 ms)")
        lines += [f"beyond the reach of its control: {key} {what}" for key, what in sorted(self._beyond.items())]
        if self.repeats:
            lines.append(f"ran again {len(self.repeats)} times for recordings that are no measurement: {'; '.join(self.repeats)}")
        lines += [f"WINDOW LATE {run_id} {begin:.3f} {end:.3f} {what}" for run_id, begin, end, what in self.late]
        if self.unjudged:
            lines.append(f"the window was late {self.unjudged} times on another machine: whether of itself says scripts/ui-lateness.py, "
                         "with the stalls of that machine")
        lines += [f"NOT MEASURED {name}: {why}" for name, why in self.without_result().items()]
        lines += [f"FAIL {message}" for message in self._failed.values()]
        return lines
