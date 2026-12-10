"""Profile matching — compare raw metrics against target profiles (heuristic)."""
import re


def _eval_constraint(actual: float, constraint: str) -> bool:
    """Evaluate a constraint like '>= -3' or '<= 0.3' against an actual value."""
    m = re.match(r'([<>]=?)\s*(-?[\d.]+)', constraint.strip())
    if not m:
        return False
    op, val = m.group(1), float(m.group(2))
    if op == '>=':
        return actual >= val
    elif op == '<=':
        return actual <= val
    elif op == '>':
        return actual > val
    elif op == '<':
        return actual < val
    return False


def match_profile(raw_metrics: dict, profile: dict) -> dict:
    """Match raw analyzer output against a target profile.

    Returns match percentage + per-metric details.
    Label: 'heuristic — target profile match, not absolute quality proof'
    """
    matches = 0
    total = 0
    details = {}

    for key, constraint in profile.items():
        if key.startswith("_"):
            continue  # skip _description, _meta etc.
        if not isinstance(constraint, str):
            continue  # skip non-constraint values

        total += 1
        actual = raw_metrics.get(key)
        if actual is None:
            details[key] = {"status": "missing", "expected": constraint}
            continue

        met = _eval_constraint(float(actual), constraint)
        if met:
            matches += 1
        details[key] = {
            "status": "pass" if met else "fail",
            "actual": float(actual),
            "expected": constraint,
        }

    return {
        "match_pct": round(matches / max(1, total) * 100, 1),
        "matched": matches,
        "total": total,
        "details": details,
        "label": "heuristic — target profile match, not absolute quality proof",
    }
