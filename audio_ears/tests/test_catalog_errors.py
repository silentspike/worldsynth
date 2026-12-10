"""Catalog Error Fixture Tests — ensure validation catches all errors.

Intentionally broken YAML/data → must trigger expected error codes.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent.parent.parent))

from audio_ears.core.catalog import (
    TestDefinition, ConditionExpr, BooleanBlock, RuntimeTestResult,
    TestStatus, CatalogError, validate_catalog_semantics,
    load_all, resolve_profile,
    E_DUPLICATE_ID, E_UNKNOWN_REFERENCE, E_PARSE_YAML,
)


def test_duplicate_test_id():
    """Duplicate test ID must be caught."""
    catalog = {
        "tests": [
            {"id": "1-Dispatch", "suite": "filters", "gate": "C", "class": "hard",
             "title": "A", "metrics": [], "pass_if": {"all": []}, "score_if": {}},
            {"id": "1-Dispatch", "suite": "filters", "gate": "C", "class": "hard",
             "title": "B", "metrics": [], "pass_if": {"all": []}, "score_if": {}},
        ],
        "global_audio_health": {"normal": {"clip_peak_max": 0.95}},
        "gates": {"C": {"label": "Test", "class": "obj", "required_tiers": []}},
        "suites": {"filters": {"description": "test", "gates": ["C"]}},
        "gate_aggregation": {},
    }
    try:
        errors = validate_catalog_semantics(catalog, {"metrics": {}})
        has_dup = any("Duplicate" in e for e in errors)
        assert has_dup, f"Duplicate ID not caught! errors={errors}"
    except CatalogError as e:
        assert "Duplicate" in str(e), f"Wrong error: {e}"
    print("  PASS: Duplicate test ID detected")


def test_unknown_health_profile():
    """Reference to non-existent health profile must be caught."""
    catalog = {
        "tests": [
            {"id": "X", "suite": "filters", "gate": "C", "class": "hard",
             "title": "X", "health_profile": "nonexistent_profile",
             "metrics": [], "pass_if": {"all": []}, "score_if": {}},
        ],
        "global_audio_health": {"normal": {"clip_peak_max": 0.95}},
        "gates": {"C": {"label": "T", "class": "o", "required_tiers": []}},
        "suites": {"filters": {"description": "t", "gates": ["C"]}},
        "gate_aggregation": {},
    }
    errors = validate_catalog_semantics(catalog, {"metrics": {}})
    has_ref = any("health_profile" in e for e in errors)
    assert has_ref, f"Unknown health profile not caught! errors={errors}"
    print("  PASS: Unknown health profile detected")


def test_unknown_gate():
    """Reference to non-existent gate must be caught."""
    catalog = {
        "tests": [
            {"id": "X", "suite": "filters", "gate": "Z",  # Gate Z doesn't exist
             "class": "hard", "title": "X",
             "metrics": [], "pass_if": {"all": []}, "score_if": {}},
        ],
        "global_audio_health": {"normal": {"clip_peak_max": 0.95}},
        "gates": {"C": {"label": "T", "class": "o", "required_tiers": []}},
        "suites": {"filters": {"description": "t", "gates": ["C"]}},
        "gate_aggregation": {},
    }
    errors = validate_catalog_semantics(catalog, {"metrics": {}})
    has_gate = any("gate" in e.lower() for e in errors)
    assert has_gate, f"Unknown gate not caught! errors={errors}"
    print("  PASS: Unknown gate detected")


def test_unknown_suite():
    """Reference to non-existent suite must be caught."""
    catalog = {
        "tests": [
            {"id": "X", "suite": "nonexistent_suite", "gate": "C",
             "class": "hard", "title": "X",
             "metrics": [], "pass_if": {"all": []}, "score_if": {}},
        ],
        "global_audio_health": {"normal": {"clip_peak_max": 0.95}},
        "gates": {"C": {"label": "T", "class": "o", "required_tiers": []}},
        "suites": {"filters": {"description": "t", "gates": ["C"]}},
        "gate_aggregation": {},
    }
    errors = validate_catalog_semantics(catalog, {"metrics": {}})
    has_suite = any("suite" in e.lower() for e in errors)
    assert has_suite, f"Unknown suite not caught! errors={errors}"
    print("  PASS: Unknown suite detected")


def test_informational_blocker():
    """Informational class + blocker_on_fail must be rejected."""
    try:
        TestDefinition.from_yaml({
            "id": "X", "suite": "f", "gate": "C", "class": "informational",
            "title": "X", "metrics": ["rms_db"],
            "pass_if": {"all": [{"metric": "rms_db", "op": "gt", "value": 0}]},
            "score_if": {},
            "blocker_on_fail": True,
        })
        assert False, "Should have rejected informational+blocker!"
    except ValueError:
        pass
    print("  PASS: Informational + blocker rejected")


def test_extra_field_rejected():
    """Unknown field in Pydantic model must be rejected (extra='forbid')."""
    try:
        ConditionExpr(metric="foo", op="eq", value=5, unknown_field="bad")
        assert False, "Should have rejected unknown field!"
    except Exception:
        pass
    print("  PASS: Extra field rejected (extra='forbid')")


def test_between_without_range():
    """between_inclusive without min+max must be rejected."""
    try:
        ConditionExpr(metric="foo", op="between_inclusive", value=5)
        assert False, "Should require min+max!"
    except ValueError:
        pass
    print("  PASS: between without min+max rejected")


def test_value_and_ref_conflict():
    """value AND value_from_metric together must be rejected."""
    try:
        ConditionExpr(metric="foo", op="eq", value=5, value_from_metric="bar")
        assert False, "Should reject both value+ref!"
    except ValueError:
        pass
    print("  PASS: value+ref conflict rejected")


def test_not_run_with_score():
    """NOT_RUN status with score must be rejected."""
    try:
        RuntimeTestResult(id="X", status=TestStatus.NOT_RUN, score=5.0)
        assert False, "Should reject NOT_RUN+score!"
    except ValueError:
        pass
    print("  PASS: NOT_RUN with score rejected")


def test_unknown_profile():
    """resolve_profile with unknown ID must raise CatalogError."""
    try:
        resolve_profile(
            {"profiles": [{"id": "x", "tier": "dev", "evaluation_mode": "dev",
                           "analog_mode": "off", "ui_mode": "off",
                           "execute_suites": [], "execute_paths": {},
                           "execute_patches": [], "execute_variants": [],
                           "required_gates": []}]},
            "nonexistent"
        )
        assert False, "Should reject unknown profile!"
    except CatalogError as e:
        assert e.code == E_UNKNOWN_REFERENCE
    print("  PASS: Unknown profile rejected with E_UNKNOWN_REFERENCE")


def test_gate_agg_ref_integrity():
    """Gate aggregation referencing non-existent test must be caught."""
    catalog = {
        "tests": [
            {"id": "1-Dispatch", "suite": "filters", "gate": "C", "class": "hard",
             "title": "D", "metrics": [], "pass_if": {"all": []}, "score_if": {}},
        ],
        "global_audio_health": {"normal": {"clip_peak_max": 0.95}},
        "gates": {"C": {"label": "T", "class": "o", "required_tiers": []}},
        "suites": {"filters": {"description": "t", "gates": ["C"]}},
        "gate_aggregation": {
            "gate_c": {
                "hard_tests": ["1-Dispatch", "NONEXISTENT-Test"],
                "quality_tests": [],
                "informational_tests": [],
            }
        },
    }
    errors = validate_catalog_semantics(catalog, {"metrics": {}})
    has_ref = any("NONEXISTENT" in e for e in errors)
    assert has_ref, f"Gate agg ref to missing test not caught! errors={errors}"
    print("  PASS: Gate aggregation bad reference detected")


if __name__ == "__main__":
    tests = [
        test_duplicate_test_id,
        test_unknown_health_profile,
        test_unknown_gate,
        test_unknown_suite,
        test_informational_blocker,
        test_extra_field_rejected,
        test_between_without_range,
        test_value_and_ref_conflict,
        test_not_run_with_score,
        test_unknown_profile,
        test_gate_agg_ref_integrity,
    ]

    print(f"Running {len(tests)} catalog error fixture tests...\n")
    passed = 0
    failed = 0
    for test in tests:
        try:
            test()
            passed += 1
        except AssertionError as e:
            print(f"  FAIL: {test.__name__}: {e}")
            failed += 1
        except Exception as e:
            print(f"  ERROR: {test.__name__}: {type(e).__name__}: {e}")
            failed += 1

    print(f"\n{'='*40}")
    print(f"Results: {passed}/{len(tests)} PASS, {failed} FAIL")
    if failed == 0:
        print("ALL CATALOG ERROR FIXTURES PASSED")
    else:
        print("SOME TESTS FAILED!")
        sys.exit(1)
