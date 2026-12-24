"""What a test measured against what it should be.

A test is built from readings. A reading says what was measured, what the
value should be, how far off it is, what is allowed for a 9 and for a 10,
and which part of the engine the value comes from. The score follows from
the distance, without steps: a test at 8.6 is nearly there, one at 4 is far
off, and both say by how much and where.

Until 2026-11-25 most suites gave 8, 9 or 10 from a ladder of thresholds
(168 of 189 oscillator tests stood at exactly 9), and a result named a value
without its target.
"""
from __future__ import annotations

import math
from dataclasses import dataclass

TARGET = 9.0
# A recording that clips, drops out or holds NaN is no measurement of the
# thing the test asks about.
UNHEALTHY_CAP = 3.0


@dataclass(frozen=True)
class Reading:
    what: str
    measured: float
    unit: str
    nine: float
    ten: float
    kind: str  # "near" (two-sided, around `target`), "at_least", "at_most"
    target: float | None = None
    where: str = ""
    hint: str = ""

    @property
    def off_by(self) -> float:
        """Signed distance: from the target (near), or past the limit of a 9 (0 inside it)."""
        if not math.isfinite(self.measured):
            return math.nan
        if self.kind == "near":
            return self.measured - float(self.target)
        if self.kind == "at_least":
            return min(0.0, self.measured - self.nine)
        return max(0.0, self.measured - self.nine)

    @property
    def score(self) -> float:
        if not math.isfinite(self.measured):
            return 0.0
        if self.kind == "near":
            error = abs(self.measured - float(self.target))
            if error <= self.ten:
                return 10.0
            if error <= self.nine:
                return 10.0 - (error - self.ten) / (self.nine - self.ten)
            # Two points for each doubling of the error past the limit of a 9.
            return max(0.0, 9.0 - 2.0 * math.log2(error / self.nine))
        # A limit: one point for each step, the step being what lies
        # between the 9 and the 10 (these are mostly dB, already a log).
        step = abs(self.ten - self.nine)
        better = (self.measured - self.nine) if self.kind == "at_least" else (self.nine - self.measured)
        return min(10.0, max(0.0, 9.0 + better / step))

    def text(self) -> str:
        if not math.isfinite(self.measured):
            return f"{self.what}: not a number"
        u = self.unit
        if self.kind == "near":
            return (f"{self.what} {self.measured:.6g} {u}, target {float(self.target):.6g} {u}, "
                    f"off by {self.off_by:+.3g} {u} (9 within {self.nine:g}, 10 within {self.ten:g})")
        word = "from" if self.kind == "at_least" else "up to"
        short = "" if self.score >= TARGET else f": {abs(self.off_by):.3g} {u} {'short' if self.kind == 'at_least' else 'over'}"
        return f"{self.what} {self.measured:.6g} {u} (9 {word} {self.nine:g}, 10 {word} {self.ten:g}){short}"

    def as_dict(self) -> dict:
        return {"what": self.what, "measured": self.measured, "target": self.target, "unit": self.unit,
                "kind": self.kind, "nine": self.nine, "ten": self.ten, "off_by": self.off_by,
                "score": round(self.score, 2), "where": self.where, "hint": self.hint}


def near(what: str, measured: float, target: float, *, nine: float, ten: float, unit: str,
         where: str = "", hint: str = "") -> Reading:
    """A value that should be `target`: a 9 within `nine` of it, a 10 within `ten`."""
    if not 0 <= ten < nine:
        raise ValueError(f"{what}: the limits of a reading are 0 <= ten < nine, got ten={ten}, nine={nine}")
    return Reading(what, float(measured), unit, float(nine), float(ten), "near", float(target), where, hint)


def at_least(what: str, measured: float, *, nine: float, ten: float, unit: str,
             where: str = "", hint: str = "") -> Reading:
    """A value that is better the higher it is (a distance to an alias): a 9 from `nine`, a 10 from `ten`."""
    if not nine < ten:
        raise ValueError(f"{what}: at_least needs nine < ten, got nine={nine}, ten={ten}")
    return Reading(what, float(measured), unit, float(nine), float(ten), "at_least", None, where, hint)


def at_most(what: str, measured: float, *, nine: float, ten: float, unit: str,
            where: str = "", hint: str = "") -> Reading:
    """A value that is better the lower it is (a noise floor): a 9 up to `nine`, a 10 up to `ten`."""
    if not ten < nine:
        raise ValueError(f"{what}: at_most needs ten < nine, got ten={ten}, nine={nine}")
    return Reading(what, float(measured), unit, float(nine), float(ten), "at_most", None, where, hint)


@dataclass(frozen=True)
class NotMeasured:
    """In a list of readings, a question of the test this sound gives no answer to, and why. It counts as neither
    passed nor failed, and every result that has one says so, a ten too."""
    what: str
    why: str


def judge(name: str, gate: str, readings: list[Reading | NotMeasured], *, health_issues: list[str] | None = None) -> dict:
    """The result of a test: as good as its worst reading, which the detail names first."""
    missing = [r for r in readings if isinstance(r, NotMeasured)]
    readings = [r for r in readings if not isinstance(r, NotMeasured)]
    if not readings:
        raise ValueError(f"{name}: a test without a reading has measured nothing")
    ordered = sorted(readings, key=lambda r: r.score)
    worst = ordered[0]
    score = worst.score
    issues = list(health_issues or [])
    if issues:
        score = min(score, UNHEALTHY_CAP)
    below = [r for r in ordered if r.score < TARGET]
    said = below if below else [worst]
    detail = "; ".join(r.text() for r in said[:4])
    if len(below) > 4:
        detail += f"; and {len(below) - 4} more below {TARGET:g}"
    if not below and len(readings) > 1:
        detail = f"{len(readings)} readings, the nearest to its limit: {detail}"
    if issues:
        detail = f"RECORDING UNHEALTHY ({', '.join(issues[:3])}) | {detail}"
    where = worst.where if below or issues else ""
    if below and worst.where:
        detail += f" | look in {worst.where}"
        if worst.hint:
            detail += f": {worst.hint}"
    if missing:
        detail += " | NOT MEASURED: " + "; ".join(f"{m.what} ({m.why})" for m in missing)
    return {
        "name": name, "gate": gate,
        "objective_score": round(score, 1), "passed": score >= TARGET,
        "detail": detail, "where": where,
        "readings": [r.as_dict() for r in ordered],
        "not_measured": [m.what for m in missing],
        "health_issues": issues,
    }


def no_verdict(name: str, gate: str, why: str) -> dict:
    """A test whose recording is missing or cannot answer its question: red, for nothing has been shown, and the run goes on."""
    return {"name": name, "gate": gate, "objective_score": 0.0, "passed": False, "detail": f"NO VERDICT: {why}",
            "where": "", "readings": [], "not_measured": [name], "health_issues": []}


class NotApplicable(Exception):
    """Raised by a judgement that has no question to ask of this sound (the pitch of a drum), with the reason."""


def not_applicable(name: str, gate: str, why: str) -> dict:
    """A test that does not fit the sound: named with its reason, counted as neither passed nor failed."""
    return {"name": name, "gate": gate, "informational": True, "not_run": why,
            "objective_score": 0.0, "passed": False, "detail": f"NOT APPLICABLE: {why}", "readings": []}


def not_built(name: str, gate: str, why: str, issue: int | None = None) -> dict:
    """A test of something the engine does not do yet: shown, with the reason, and scored by nothing.

    The functions are rebuilt one by one; a test of one that has not been
    reported a 9 (O24 for MPE, which nothing sends), which read as done.
    """
    reason = f"{why} (#{issue})" if issue else why
    return {"name": name, "gate": gate, "informational": True, "not_run": reason,
            "objective_score": 0.0, "passed": False, "detail": f"NOT RUN: {reason}", "readings": []}
