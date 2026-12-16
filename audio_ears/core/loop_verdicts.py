"""A suite's own verdicts on the UR22 copies of its takes.

Where a test is judged from its recordings alone, the copy that went
through the interface can be judged by the same rule. `judge_copies` does
that for every test a suite names; what the loop changes about a measure
is the business of the rule, which is told that it reads a copy.
"""
from collections.abc import Callable, Sequence

import numpy as np

Take = tuple[np.ndarray, int]
Rule = Callable[[Sequence[Take]], dict]

# A copy shorter than this holds nothing a rule could read.
SHORTEST_S = 0.25


def _unread(take: Take, limit_db: float) -> str:
    """Why a copy cannot be judged, or nothing. A rule that looks for a fault finds none in silence and would pass it."""
    signal, sr = take
    if len(signal) < int(SHORTEST_S * sr):
        return f"{len(signal) / sr:.2f} s long"
    level_db = 10.0 * float(np.log10(max(float(np.mean(signal ** 2)), 1e-30)))
    return f"silent ({level_db:.0f} dBFS)" if not level_db > limit_db else ""


def judge_copies(results: list[dict], calibration: dict, rules: dict[str, tuple[Sequence[str], Rule]]) -> None:
    """Write `ur22_score` and `ur22_detail` of each result whose name has a rule.

    `rules`: test name -> (its recordings, the rule over their copies, mono).
    A copy that is missing, silent or too short is 0, and the comparison of the copy with the
    capture (`ur22_verify_score`) stands where it is the lower one.
    """
    from .capture import load_ur22_segment
    from .path_scoring import _silence_limit_db

    for result in results:
        if result.get("name") not in rules:
            continue
        names, rule = rules[result["name"]]
        result["ur22_semantic"] = True
        takes: list[Take] = []
        missing = []
        for name in names:
            loaded = load_ur22_segment(name, calibration=calibration)
            if loaded is None:
                missing.append(name)
                continue
            left, right, sr = loaded
            takes.append((0.5 * (np.asarray(left, dtype=np.float64) + np.asarray(right, dtype=np.float64)), sr))
        if missing:
            result["ur22_score"] = 0.0
            result["ur22_detail"] = f"no loopback recording of {', '.join(missing)}"
            continue
        unread = [f"{name} {why}" for name, take in zip(names, takes) if (why := _unread(take, _silence_limit_db(calibration)))]
        if unread:
            result["ur22_score"] = 0.0
            result["ur22_detail"] = f"loopback recording not measured: {', '.join(unread)}"
            continue
        judged = rule(takes)
        score = float(judged["objective_score"])
        verify = result.get("ur22_verify_score")
        if verify is not None:
            score = min(score, float(verify))
        result["ur22_score"] = round(score, 1)
        result["ur22_detail"] = judged["detail"]
