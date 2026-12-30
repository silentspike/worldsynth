"""DEPRECATED — Legacy gate evaluation. Use gate_aggregator.py instead.

This module is kept for backward compatibility with __main__.py and
report_html_v2.py. New code MUST use audio_ears.core.gate_aggregator.

The canonical gate logic is defined in:
  - tests_catalog.yaml (gate_aggregation rules)
  - gate_aggregator.py (catalog-driven aggregation)

Legacy gates A-F functions remain here until __main__.py is migrated
to catalog-driven profiles.
"""
from dataclasses import dataclass, field
from enum import Enum
from typing import Any

from .reading import TARGET


class GateID(str, Enum):
    A = "A"  # Format/Host/Compliance
    B = "B"  # RT/System-Safety
    C = "C"  # Objective DSP
    D = "D"  # Analog Verification
    E = "E"  # Premium/Musical Quality
    F = "F"  # Listening/Abnahme


GATE_NAMES = {
    GateID.A: "Format / Host / Compliance",
    GateID.B: "RT / System-Safety",
    GateID.C: "Objective DSP",
    GateID.D: "Analog Verification",
    GateID.E: "Premium / Musical Quality",
    GateID.F: "Listening / Abnahme",
}


@dataclass
class GateResult:
    gate: GateID
    passed: bool
    tests: list[dict] = field(default_factory=list)
    summary: str = ""
    blocker: str = ""  # non-empty = why this gate blocks release
    # Measured but not judged here: timing is judged on the appliance alone,
    # a desktop's load is not its own. Or not checked: there is no baseline
    # to compare with. Such a gate blocks nothing and lets nothing through:
    # the verdict is TIMING UNCHECKED or INCOMPLETE, not GO.
    undecided: bool = False

    @property
    def score(self) -> float:
        decisive = [t for t in self.tests if not t.get("informational")]
        if not decisive:
            return 0
        return sum(t.get("objective_score", 0) for t in decisive) / len(decisive)

    @property
    def pass_count(self) -> int:
        return sum(1 for t in self.tests if not t.get("informational") and t.get("passed"))

    @property
    def total_count(self) -> int:
        return sum(1 for t in self.tests if not t.get("informational"))


@dataclass
class ReleaseDecision:
    gates: dict[GateID, GateResult] = field(default_factory=dict)
    # What a path found that no gate reads (the pass through the UI): each
    # entry blocks the release like a failed gate.
    path_blockers: list[str] = field(default_factory=list)

    @property
    def release_allowed(self) -> bool:
        return all(g.passed for g in self.gates.values()) and not self.path_blockers

    @property
    def verdict(self) -> str:
        """GO; NO-GO when a gate fails or a path blocks. When everything judged passes: INCOMPLETE with a test that
        was not checked, TIMING UNCHECKED when a timing gate was only measured (desktop)."""
        decided = [g for g in self.gates.values() if not g.undecided]
        if self.path_blockers or not all(g.passed for g in decided):
            return "NO-GO"
        if any(g.undecided and g.gate != GateID.B for g in self.gates.values()):
            return "INCOMPLETE"
        if any(g.undecided for g in self.gates.values()):
            return "TIMING UNCHECKED"
        return "GO"

    @property
    def blockers(self) -> list[str]:
        return [f"Gate {g.gate.value}: {g.blocker}" for g in self.gates.values()
                if not g.passed and not g.undecided and g.blocker] + list(self.path_blockers)

    def all_tests(self) -> list[dict]:
        results = []
        for g in self.gates.values():
            results.extend(g.tests)
        return results


def evaluate_gate_a(
    vst3_result: dict | None = None,
    clap_result: dict | None = None,
    required_formats: list[str] | None = None,
    skipped_formats: dict[str, str] | None = None,
) -> GateResult:
    """Gate A: Format/Host/Compliance. pluginval + clap-validator."""
    tests = []
    required = set(required_formats or [])
    skipped = skipped_formats or {}
    if vst3_result:
        tests.append({
            "name": "A-pluginval",
            "objective_score": 10 if vst3_result.get("passed") else 0,
            "passed": vst3_result.get("passed", False),
            "gate": "compliance",
            "detail": vst3_result.get("error") or f"strictness={vst3_result.get('strictness', '?')}",
        })
        required.discard("vst3")
    if clap_result:
        tests.append({
            "name": "A-clap-validator",
            "objective_score": 10 if clap_result.get("passed") else 0,
            "passed": clap_result.get("passed", False),
            "gate": "compliance",
            "detail": clap_result.get("error", "OK"),
        })
        required.discard("clap")
    for skipped_format, reason in sorted(skipped.items()):
        label = "A-pluginval" if skipped_format == "vst3" else "A-clap-validator"
        tests.append({
            "name": f"{label}-Skip",
            "objective_score": 0,
            "passed": True,
            "informational": True,
            "gate": "compliance",
            "detail": reason,
        })
    for missing_format in sorted(required):
        label = "A-pluginval" if missing_format == "vst3" else "A-clap-validator"
        tests.append({
            "name": f"{label}-Config",
            "objective_score": 0,
            "passed": False,
            "gate": "compliance",
            "detail": f"No {missing_format.upper()} validation target provided or discovered",
        })
    if not tests:
        tests.append({
            "name": "A-ValidationConfig",
            "objective_score": 0,
            "passed": False,
            "gate": "compliance",
            "detail": "No VST3 or CLAP validation path provided",
        })
    decisive_tests = [test for test in tests if not test.get("informational")]
    all_pass = bool(decisive_tests) and all(t["passed"] for t in decisive_tests)
    skipped_count = sum(1 for test in tests if test.get("informational"))
    summary = f"{sum(1 for t in decisive_tests if t['passed'])}/{len(decisive_tests)} validators passed"
    if skipped_count:
        summary += f" | {skipped_count} skipped"
    return GateResult(
        gate=GateID.A, passed=all_pass, tests=tests,
        summary=summary,
        blocker="" if all_pass else "Plugin format validation failed or was not configured",
    )


def evaluate_gate_b(xrun_count: int | None = None,
                    stress_result: dict | None = None, decides: bool = True, why_not: str = "desktop") -> GateResult:
    """Gate B: RT/System-Safety.

    `xrun_count` is the number of xruns the engine reported during the run.
    None means it was not measured, which does not pass: the value used to be
    a hard-coded 0, so the check could never fail.
    A check "B-TwoPhase" (capture and analysis separated) stood here,
    passed by every caller as a constant True: it measured nothing and is
    gone (#538, A14).
    """
    tests = []
    xruns_ok = xrun_count is not None and xrun_count == 0
    tests.append({
        "name": "B-XRuns",
        "objective_score": 10 if xruns_ok else 0,
        "passed": xruns_ok,
        "gate": "rt_safety",
        "detail": "XRun counters not available: not measured" if xrun_count is None
        else f"{xrun_count} XRuns detected",
    })
    if stress_result:
        stress_ok = stress_result.get("passed", False)
        tests.append({
            "name": "B-StressTest",
            "objective_score": 10 if stress_ok else stress_result.get("score", 0),
            "passed": stress_ok,
            "gate": "rt_safety",
            "detail": stress_result.get("detail", ""),
        })
    if not decides:
        # A desktop instance (site.timing_not_decided): what it counted is reported, not judged. Timing
        # is the appliance's; on a desktop other builds run
        # beside the engine, and one overrun under such load set a release
        # NO-GO (golden, 2026-12-02, three builds beside it).
        for t in tests:
            t["informational"] = True
            t["detail"] += f" (not decided: {why_not}, timing is the appliance's)"
        counted = "not measured" if xrun_count is None else f"{xrun_count} XRuns"
        return GateResult(gate=GateID.B, passed=False, tests=tests, undecided=True,
                          summary=f"not decided ({why_not}): {counted}")
    all_pass = all(t["passed"] for t in tests)
    return GateResult(
        gate=GateID.B, passed=all_pass, tests=tests,
        summary=f"{sum(1 for t in tests if t['passed'])}/{len(tests)} RT checks passed",
        blocker="" if all_pass else "RT safety violation",
    )


# Gate C: what every quality test has to reach (tests_catalog.yaml,
# gate_aggregation.gate_c.min_quality_score). The gate asked for an average
# of 8.5: twenty tests at 9 and one at 3 are 8.71, and the one at 3 was let
# through (audit 2026-11-25, K3). The project's bar is 9 for every test.
QUALITY_TARGET = 9.0


def evaluate_gate_c(test_results: list[dict]) -> GateResult:
    """Gate C: Objective DSP. Hard gate = ALL mandatory tests must pass."""
    # An informational test is shown and decides nothing (a noise floor
    # that is only reported, a function that is not built yet).
    shown = [t for t in test_results if t.get("informational")
             and t.get("gate") in ("hard", "quality")]
    test_results = [t for t in test_results if not t.get("informational")]
    hard_tests = [t for t in test_results if t.get("gate") == "hard"]
    quality_tests = [t for t in test_results if t.get("gate") == "quality"]
    digital_tests = [t for t in test_results if t.get("gate") == "digital"]
    all_tests = hard_tests + quality_tests + shown + [{**t, "informational": True} for t in digital_tests]

    # Every hard test passes, and every quality test reaches the target: one
    # by one, worst first, each with its score, so the gate says what to
    # work on. A quality test without a score has not been measured.
    blockers = []
    failed_hard = [t["name"] for t in hard_tests if not t.get("passed")]
    if failed_hard:
        blockers.append(f"Hard gate FAIL: {', '.join(failed_hard)}")
    below = []
    for t in quality_tests:
        score = t.get("objective_score")
        if score is None or float(score) < QUALITY_TARGET or not t.get("passed"):
            below.append((float(score) if score is not None else -1.0, t["name"]))
    if below:
        named = ", ".join(f"{name} ({score:g})" if score >= 0 else f"{name} (no score)" for score, name in sorted(below))
        blockers.append(f"Quality below {QUALITY_TARGET:g}: {named}")
    gate_pass = not blockers
    blocker = "; ".join(blockers)

    return GateResult(
        gate=GateID.C, passed=gate_pass, tests=all_tests,
        summary=f"Hard: {sum(1 for t in hard_tests if t.get('passed'))}/{len(hard_tests)} | "
                f"Quality: {sum(1 for t in quality_tests if t.get('passed'))}/{len(quality_tests)} | "
                f"Digital: {len(digital_tests)} informational",
        blocker=blocker,
    )


# The kinds of test whose sound is judged on the UR22 copy too (the rule: every test on all three
# paths). taste and regression (gate E) were left out, and the taste gate, the golden patches and
# the regression suite were "digital-only" for gate D (#538, 2026-12-02). So there is no list of the
# kinds that need a verdict any more: every decisive test needs one, of whatever kind it says it is,
# unless its kind stands here with the reason, or its result gives one in `not_over_the_loop`.
NO_SOUND = {
    "rt_safety": "counts late blocks and dropouts inside the engine: there is no sound to judge",
    "timing": "the time the processor takes: there is no sound to judge",
    "plugin": "the plugin renders to memory, by itself: nothing of it is played over the loop",
}


def why_not_over_the_loop(test: dict) -> str:
    """The reason a decisive test needs no verdict on its copy, "" where it needs one."""
    return str(test.get("not_over_the_loop") or "").strip() or NO_SOUND.get(str(test.get("gate")), "")


def evaluate_gate_d(
    calibration: dict,
    ur22_results: list[dict],
    test_results: list[dict] | None = None,
    capture_checked: bool = False,
    capture_overruns: int | None = None,
    analog_path: bool = True,
) -> GateResult:
    """Gate D: Analog Verification. Calibration valid + UR22 plausible.

    Without `analog_path` (a run of the internal path alone, --path internal:
    a session measuring an engine of its own on a development desktop, #536) the gate
    is not measured, and says so; it is no failure of the run.

    With `capture_checked` the UR22 recording itself is judged as well:
    `capture_overruns` is the number of overruns arecord logged (None: the log
    could not be read). Lost samples shift every later segment, so the analog
    comparison of such a run is not trustworthy.
    """
    tests = []

    if not analog_path:
        tests.append({
            "name": "D-Analog-NotMeasured",
            "objective_score": 0,
            "passed": True,
            "informational": True,
            "gate": "analog",
            "detail": "the analog path was not asked for (--path internal): not measured",
        })
        return GateResult(gate=GateID.D, passed=True, tests=tests,
                          summary="not measured (--path internal)", blocker="")

    # What was not checked has no copy to judge; gate E stays open over it.
    decisive_tests = [t for t in (test_results or []) if not t.get("informational")
                      and not (t.get("not_checked") and t.get("ur22_score") is None and t.get("ur22_verify_score") is None)]
    analog_tests = [t for t in decisive_tests if not why_not_over_the_loop(t)]
    excused = [{
        "name": f"D-NotOverTheLoop-{t.get('name')}", "suite": t.get("suite"), "objective_score": 0, "passed": True,
        "informational": True, "gate": "analog", "detail": why_not_over_the_loop(t),
    } for t in decisive_tests if why_not_over_the_loop(t)]
    analog_required = bool(analog_tests)

    if test_results is not None and not analog_required:
        tests.append({
            "name": "D-Analog-NotRequired",
            "objective_score": 0,
            "passed": True,
            "informational": True,
            "gate": "analog",
            "detail": "no decisive test with a sound to judge — no analog gate required",
        })
        tests += excused
        return GateResult(
            gate=GateID.D,
            passed=True,
            tests=tests,
            summary="skipped: no decisive test with a sound to judge",
            blocker="",
        )

    if capture_checked:
        capture_ok = capture_overruns == 0
        tests.append({
            "name": "D-UR22-Capture",
            "objective_score": 10 if capture_ok else 0,
            "passed": capture_ok,
            "gate": "analog",
            "detail": "arecord log not available — sample loss unknown" if capture_overruns is None
            else ("no samples lost" if capture_ok
                  else f"{capture_overruns} overrun(s): the UR22 recording lost samples (measurement fault, not an engine fault)"),
        })

    # Calibration validity
    cal_valid = True
    noise_floor = calibration.get("ur22_noise_floor_db", calibration.get("noise_floor_dB", -200))
    if noise_floor < -100 or noise_floor > -20:
        cal_valid = False
    tests.append({
        "name": "D-Calibration",
        "objective_score": 10 if cal_valid else 0,
        "passed": cal_valid,
        "gate": "analog",
        "detail": f"noise_floor={noise_floor:.1f}dB",
    })

    tests += excused
    beside = f" | {len(excused)} not over the loop, each with its reason" if excused else ""
    scored_analog_tests = [
        t for t in analog_tests
        if "ur22_verify_score" in t or "ur22_score" in t
    ]
    if scored_analog_tests:
        passed_scores = 0
        for result in scored_analog_tests:
            # What the copy is like beside the capture, and what the suite itself found in it: the lower one
            # counts. The first alone was read, and a copy a suite had failed left the gate green.
            found = [float(result[key]) for key in ("ur22_verify_score", "ur22_score") if result.get(key) is not None]
            score = min(found, default=None)
            # Every recording of the group has to hold, not just their average.
            worst = result.get("ur22_verify_min")
            # The target of every test on every path (it was 8 here).
            worst_ok = worst is None or float(worst) >= QUALITY_TARGET
            passed = score is not None and score >= QUALITY_TARGET and worst_ok
            passed_scores += 1 if passed else 0
            tests.append({
                "name": f"D-UR22-{result.get('name')}",
                "suite": result.get("suite"), "judges": result.get("name"),
                "objective_score": score if score is not None else 0,
                "passed": passed,
                "gate": "analog",
                "detail": (
                    f"worst recording {float(worst):.1f}: {result.get('ur22_verify_worst', '')}"
                    if not worst_ok
                    else result.get("ur22_detail") if score is not None and score < QUALITY_TARGET and result.get("ur22_detail")
                    else result.get("ur22_verify_detail")
                    or result.get("ur22_detail")
                    or ("score unavailable" if score is None else f"score={score:.1f}")
                ),
            })

        # A test that needs a verdict on its copy and has none is no pass: one test with a verdict
        # made the others of its suite disappear here ("5/5" where 21 needed one).
        judged = {id(t) for t in scored_analog_tests}
        without = [t for t in analog_tests if id(t) not in judged]
        tests += [{
            "name": f"D-UR22-{t.get('name')}", "suite": t.get("suite"), "judges": t.get("name"),
            "objective_score": 0, "passed": False, "gate": "analog", "detail": "no verdict on its copy over the loop",
        } for t in without]

        all_pass = all(t["passed"] for t in tests)
        total_scores = len(scored_analog_tests) + len(without)
        return GateResult(
            gate=GateID.D, passed=all_pass, tests=tests,
            summary=f"Cal: {'valid' if cal_valid else 'INVALID'} | UR22 scores: {passed_scores}/{total_scores}{beside}",
            blocker="" if all_pass else "Analog verification failed — run invalid",
        )

    required_ur22_names: set[str] | None = None
    if test_results is not None:
        required_ur22_names = {str(t.get("name")) for t in analog_tests}
        ur22_results = [
            r for r in ur22_results
            if str(r.get("name", "")).removeprefix("ui_") in required_ur22_names
        ]

    # UR22 signal presence
    ur22_with_signal = sum(1 for r in ur22_results if r.get("ur22_rms", -200) > -60)
    ur22_total = len(ur22_results)
    ur22_ok = ur22_with_signal >= ur22_total * 0.8 if ur22_total > 0 else False
    tests.append({
        "name": "D-UR22-Signal",
        "objective_score": 10 if ur22_ok else (5 if ur22_with_signal > 0 else 0),
        "passed": ur22_ok,
        "gate": "analog",
        "detail": f"{ur22_with_signal}/{ur22_total} segments with signal",
    })

    all_pass = all(t["passed"] for t in tests)
    # No UR22 judgement for any test that needs one: say how many needed one (it read "0/0").
    needed = f" of {len(analog_tests)} test(s) needing it" if test_results is not None else ""
    return GateResult(
        gate=GateID.D, passed=all_pass, tests=tests,
        summary=f"Cal: {'valid' if cal_valid else 'INVALID'} | UR22: {ur22_with_signal}/{ur22_total}{needed}{beside}",
        blocker="" if all_pass else "Analog verification failed — run invalid",
    )


# The kinds of test the catalog's gate E holds (tests_catalog.yaml,
# gate_aggregation.gate_e.subdomains): premium and regression. No gate read
# the regression, and a sound that had changed changed no decision (#538).
# "taste" (the taste gate and the golden patches) was read by no gate at
# all: their suites were released on the dropout count alone (audit
# 2026-11-25, H5).
GATE_E_KINDS = ("premium", "regression", "taste")


def name_the_gate(results: list[dict]) -> list[str]:
    """Give every result a gate; returns the names of those that had none.

    Gate C reads `hard`, `quality` and `digital`, gate B `rt_safety`, gate E
    its three kinds. A result without the field was read by no gate: the
    envelope tests of lfo_env, the three of scene_morph, the performance
    and vocoder_formant suites counted for nothing.
    Such a result is a quality test, unless it says it is informational.
    """
    unnamed = []
    for result in results:
        if isinstance(result, dict) and not result.get("gate"):
            result["gate"] = "quality"
            unnamed.append(str(result.get("name")))
    return unnamed


def hold_to_target(results: list[dict]) -> list[str]:
    """No judged test passes below TARGET, whatever its suite says; returns the names of those that had.

    Suites count hits or compare with a limit of their own ("2 of 3 cutoffs"), and said "passed" beside a
    score that the gates call a fail.
    """
    below = []
    for result in results:
        if not isinstance(result, dict) or result.get("informational") or not result.get("passed"):
            continue
        score = result.get("objective_score")
        if result.get("gate") in ("hard", "quality", *GATE_E_KINDS) and score is not None and float(score) < TARGET:
            result["passed"] = False
            below.append(str(result.get("name")))
    return below


def gate_e_results(all_results: list[dict]) -> list[dict]:
    """The results gate E judges: not what is informational (the material of
    a test, which has no score of its own: objective_score None)."""
    return [r for r in all_results if r.get("gate") in GATE_E_KINDS and not r.get("informational")]


def evaluate_gate_e(premium_results: list[dict]) -> GateResult:
    """Gate E: Premium/Musical Quality. No single test below minimum."""
    # A premium test is done at 9 (tests_catalog.yaml, quality_target): 8 is
    # a functional pass and blocks the release. Until WP-508 a test that had
    # passed with 8 was let through here, while the copy of this gate that
    # runs on the appliance has always asked for 9.
    min_score = 9
    # What had no baseline to be compared with is not below anything: it
    # holds the gate all the same, under its own name. So does one that was
    # compared inside, with a score, and through the window with nothing.
    unchecked = [t["name"] for t in premium_results if t.get("not_checked")]
    low = [t["name"] for t in premium_results
           if t.get("objective_score", 0) < min_score and not t.get("not_checked")]
    all_pass = not low and not unchecked and len(premium_results) > 0
    blockers = ([f"Premium below minimum: {', '.join(low)}"] if low or not unchecked else []) + (
        [f"not checked: {', '.join(unchecked)}"] if unchecked else [])
    compared = len(premium_results) - len(unchecked)

    return GateResult(
        gate=GateID.E, passed=all_pass, undecided=bool(unchecked and not low), tests=premium_results,
        summary=f"{sum(1 for t in premium_results if t.get('passed') and not t.get('not_checked'))}/{compared} premium tests"
                + (f", {len(unchecked)} not checked" if unchecked else ""),
        blocker="" if all_pass else "; ".join(blockers),
    )


def evaluate_gate_f(listening_results: list[dict] | None = None) -> GateResult:
    """Gate F: Listening/Abnahme. BS.1116 / MUSHRA blind tests."""
    if not listening_results:
        return GateResult(
            gate=GateID.F, passed=False, tests=[{
                "name": "F-BlindTest",
                "objective_score": 0,
                "passed": False,
                "gate": "listening",
                "detail": "Not yet performed",
            }],
            summary="No listening tests performed",
            blocker="Blind listening tests required for release",
        )

    all_pass = all(t.get("passed") for t in listening_results)
    return GateResult(
        gate=GateID.F, passed=all_pass, tests=listening_results,
        summary=f"{sum(1 for t in listening_results if t.get('passed'))}/{len(listening_results)} listening tests",
        blocker="" if all_pass else "Blind test not passed",
    )


def build_release_decision(
    gate_a: GateResult | None = None,
    gate_b: GateResult | None = None,
    gate_c: GateResult | None = None,
    gate_d: GateResult | None = None,
    gate_e: GateResult | None = None,
    gate_f: GateResult | None = None,
) -> ReleaseDecision:
    """Combine all gates into a release decision."""
    decision = ReleaseDecision()
    for gate in [gate_a, gate_b, gate_c, gate_d, gate_e, gate_f]:
        if gate:
            decision.gates[gate.gate] = gate
    return decision
