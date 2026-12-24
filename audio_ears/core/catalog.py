"""WorldSynth QA System v3 — Pydantic Models + YAML Loader + Validator.

SSOT chain: YAML files → Pydantic models → semantic validation → RuntimeContext.
All models use strict mode (extra='forbid') — unknown fields are errors.
"""
from __future__ import annotations

from enum import Enum
from pathlib import Path
from typing import Any, Literal

import yaml
from pydantic import BaseModel, ConfigDict, field_validator, model_validator


# =============================================================================
# Enums
# =============================================================================

class TestClass(str, Enum):
    HARD = "hard"
    QUALITY = "quality"
    INFORMATIONAL = "informational"


class TestStatus(str, Enum):
    PASS = "PASS"
    FAIL = "FAIL"
    NOT_RUN = "NOT_RUN"
    INFO = "INFO"


class Operator(str, Enum):
    EQ = "eq"
    NE = "ne"
    GT = "gt"
    GTE = "gte"
    LT = "lt"
    LTE = "lte"
    BETWEEN_INCLUSIVE = "between_inclusive"
    BETWEEN_EXCLUSIVE = "between_exclusive"


class EvaluationMode(str, Enum):
    DEV = "dev"
    REVIEW = "review"
    RELEASE = "release"


class AnalogMode(str, Enum):
    OFF = "off"
    PLAUSIBILITY = "plausibility"
    SEMANTIC = "semantic"


class UIMode(str, Enum):
    OFF = "off"
    ADVISORY = "advisory"
    REQUIRED = "required"


class UR22Mode(str, Enum):
    PLAUSIBILITY = "plausibility"
    SEMANTIC = "semantic"


# =============================================================================
# Core Models
# =============================================================================

class ConditionExpr(BaseModel):
    """Single metric condition: metric OP value."""
    model_config = ConfigDict(extra="forbid")

    metric: str
    op: Operator
    value: Any | None = None
    min: float | None = None
    max: float | None = None
    value_from_metric: str | None = None

    @model_validator(mode="after")
    def validate_value_xor_ref(self) -> "ConditionExpr":
        has_value = self.value is not None
        has_ref = self.value_from_metric is not None
        has_range = self.min is not None or self.max is not None

        if self.op in (Operator.BETWEEN_INCLUSIVE, Operator.BETWEEN_EXCLUSIVE):
            if self.min is None or self.max is None:
                raise ValueError(
                    f"Operator '{self.op.value}' requires both 'min' and 'max'"
                )
            return self

        if has_value and has_ref:
            raise ValueError("Cannot have both 'value' and 'value_from_metric'")
        if not has_value and not has_ref and not has_range:
            raise ValueError("Must have 'value', 'value_from_metric', or 'min'+'max'")
        return self


class BooleanBlock(BaseModel):
    """Boolean logic: all (AND) or any (OR) of conditions."""
    model_config = ConfigDict(extra="forbid")

    all: list[ConditionExpr] | None = None
    any: list[ConditionExpr] | None = None

    @model_validator(mode="after")
    def validate_one_mode(self) -> "BooleanBlock":
        if self.all is not None and self.any is not None:
            raise ValueError("BooleanBlock must have 'all' OR 'any', not both")
        if self.all is None and self.any is None:
            raise ValueError("BooleanBlock must have 'all' or 'any'")
        return self


class ScoreIfBlock(BaseModel):
    """Score branching: checked in priority order."""
    model_config = ConfigDict(extra="forbid")

    perfect_pass: BooleanBlock | None = None
    strong_pass: BooleanBlock | None = None
    # 'pass' is a Python keyword, use alias
    pass_: BooleanBlock | None = None
    soft_fail: BooleanBlock | None = None
    hard_fail: BooleanBlock | None = None
    total_fail: BooleanBlock | None = None
    informational: BooleanBlock | None = None

    model_config = ConfigDict(extra="forbid", populate_by_name=True)

    @classmethod
    def from_yaml(cls, data: dict) -> "ScoreIfBlock":
        """Parse from YAML where 'pass' key is allowed."""
        if "pass" in data:
            data = {**data, "pass_": data.pop("pass")}
        return cls(**data)


class HealthProfile(BaseModel):
    """Audio health check thresholds."""
    model_config = ConfigDict(extra="forbid")

    clip_peak_max: float
    dropout_window_ms: float = 50.0
    dropout_floor_dbfs: float = -60.0
    max_dropouts: int = 0
    allow_nan: bool = False
    explosion_rms_max_db: float = 0.0
    dc_offset_max: float = 0.01


class SourcePolicy(BaseModel):
    """Which signal path counts for scoring."""
    model_config = ConfigDict(extra="forbid")

    primary_path: str = "internal"
    allowed_paths: list[str] = ["internal"]
    gate_relevant_paths: list[str] = ["internal"]
    ur22_mode: UR22Mode = UR22Mode.PLAUSIBILITY


class RepeatPolicy(BaseModel):
    """How many times to run and how to aggregate."""
    model_config = ConfigDict(extra="forbid")

    runs: int = 1
    aggregate: Literal["median", "worst", "mean", "best"] = "median"
    fail_if_any_fail: bool = False


class TestDefinition(BaseModel):
    """Single test definition from tests_catalog.yaml."""
    model_config = ConfigDict(extra="forbid")

    id: str
    suite: str
    gate: str
    class_: TestClass  # 'class' is reserved in Python
    title: str
    description: str = ""
    health_profile: str = "normal"
    weight: float = 1.0
    metrics: list[str]
    pass_if: BooleanBlock
    score_if: dict[str, Any]  # parsed separately via ScoreIfBlock.from_yaml
    blocker_on_fail: bool = False
    named_blocker: str | None = None
    not_run_if: BooleanBlock | None = None
    applicability: BooleanBlock | None = None
    source_policy: SourcePolicy | None = None
    repeat_policy: RepeatPolicy | None = None

    @classmethod
    def from_yaml(cls, data: dict) -> "TestDefinition":
        """Parse from YAML where 'class' key is used."""
        d = dict(data)
        if "class" in d:
            d["class_"] = d.pop("class")
        if "pass_if" in d:
            d["pass_if"] = BooleanBlock(**d["pass_if"])
        return cls(**d)

    @model_validator(mode="after")
    def validate_informational_no_blocker(self) -> "TestDefinition":
        if self.class_ == TestClass.INFORMATIONAL and self.blocker_on_fail:
            raise ValueError(
                f"Test '{self.id}': informational tests cannot have blocker_on_fail=True"
            )
        return self


class GateSubdomain(BaseModel):
    """Gate E subdomain definition."""
    model_config = ConfigDict(extra="forbid")

    tests: list[str]
    description: str = ""


class GateAggregation(BaseModel):
    """Gate aggregation rules."""
    model_config = ConfigDict(extra="forbid")

    hard_tests: list[str] = []
    quality_tests: list[str] = []
    informational_tests: list[str] = []
    fail_if_any_hard_fail: bool = True
    min_quality_average_score: float = 8.5
    # What every quality test has to reach by itself (gates.py QUALITY_TARGET).
    min_quality_score: float = 9.0
    fail_on_named_blockers: list[str] = []
    subdomains: dict[str, GateSubdomain] | None = None
    aggregate_per_subdomain: bool = False
    report_as_sections: bool = False


class GateDefinition(BaseModel):
    """Gate definition (A-F)."""
    model_config = ConfigDict(extra="forbid")

    label: str
    class_: str  # 'class' reserved
    required_tiers: list[str]

    @classmethod
    def from_yaml(cls, data: dict) -> "GateDefinition":
        d = dict(data)
        if "class" in d:
            d["class_"] = d.pop("class")
        return cls(**d)


# =============================================================================
# Metrics Catalog Model
# =============================================================================

class ValueDomain(BaseModel):
    """Value constraints for a metric."""
    model_config = ConfigDict(extra="forbid")

    type: str  # float, integer, boolean
    unit: str
    allow_negative: bool = False
    allow_null: bool = False
    only_finite: bool = True


class MetricDefinition(BaseModel):
    """Single metric from metrics_catalog.yaml."""
    model_config = ConfigDict(extra="forbid")

    analyzer: str
    function: str | None = None
    description: str | None = None
    preprocessing: dict[str, Any] | None = None
    value_domain: ValueDomain
    diagnostic_limits: dict[str, float] | None = None
    input: str | None = None
    segments: int | None = None
    channel_mode: str | None = None
    fft_size: int | None = None
    hop_size: int | None = None
    peak_detection: dict[str, Any] | None = None
    unit: str | None = None


# =============================================================================
# Patch Models
# =============================================================================

class PatchSynth(BaseModel):
    """Synth configuration within a patch."""
    model_config = ConfigDict(extra="forbid")

    voices: int
    oscillators: list[dict[str, Any]]
    sub: dict[str, Any] | None = None
    noise: dict[str, Any] | None = None
    amp_env: dict[str, Any] | None = None
    filter: dict[str, Any] | None = None
    phaser: dict[str, Any] | None = None
    modulation: list[dict[str, Any]] | None = None
    output: dict[str, Any] | None = None


class PatchAssertions(BaseModel):
    """Expected test results for a patch."""
    model_config = ConfigDict(extra="forbid")

    tests: list[str]
    expected: dict[str, dict[str, Any]] = {}


class PatchDefinition(BaseModel):
    """Golden patch definition."""
    model_config = ConfigDict(extra="forbid")

    id: str
    name: str
    category: str
    target_filters: list[str]
    midi_pattern_id: str
    test_focus: list[str]
    warmup_ms: int = 200
    analysis_window_start_ms: int = 300
    analysis_window_end_ms: int = -100
    synth: PatchSynth
    assertions: PatchAssertions | None = None


class MIDINote(BaseModel):
    """Single MIDI note in a pattern."""
    model_config = ConfigDict(extra="forbid")

    bar: int
    beat: float
    note: int
    velocity: int
    length_beats: float
    glide_to_next: bool = False


class MIDIPattern(BaseModel):
    """MIDI pattern definition."""
    model_config = ConfigDict(extra="forbid")

    id: str
    bars: int
    notes: list[MIDINote]


class MacroTarget(BaseModel):
    """Single macro target."""
    model_config = ConfigDict(extra="forbid")

    param_id: int
    amount: float


class MacroDefinition(BaseModel):
    """Macro definition."""
    model_config = ConfigDict(extra="forbid")

    id: str
    name: str
    description: str = ""
    targets: list[MacroTarget] | None = None
    per_filter_targets: dict[str, list[MacroTarget]] | None = None


class RenderVariant(BaseModel):
    """Render variant (dry, slow_mod, extreme_mod)."""
    model_config = ConfigDict(extra="forbid")

    id: str
    description: str = ""
    macro_states: dict[str, float]


# =============================================================================
# Runtime Models
# =============================================================================

class RunProfile(BaseModel):
    """Run profile configuration."""
    model_config = ConfigDict(extra="forbid")

    id: str
    tier: str
    description: str = ""
    evaluation_mode: EvaluationMode
    analog_mode: AnalogMode
    ui_mode: UIMode
    release_evaluable: bool = False
    execute_suites: list[str]
    execute_paths: dict[str, bool]
    execute_patches: list[str]
    execute_variants: list[str]
    required_gates: list[str]


class PathResult(BaseModel):
    """Result for a single signal path."""
    model_config = ConfigDict(extra="forbid")

    executed: bool = False
    valid: bool = False
    score: float | None = None
    status: TestStatus | None = None
    mode: str | None = None  # plausibility | semantic (for UR22)


class HealthResult(BaseModel):
    """Health check result."""
    model_config = ConfigDict(extra="forbid")

    ok: bool
    findings: list[str] = []


class RuntimeTestResult(BaseModel):
    """Result of a single test execution."""
    model_config = ConfigDict(extra="forbid")

    id: str
    status: TestStatus
    score: float | None = None
    path_results: dict[str, PathResult] = {}
    health: HealthResult | None = None
    metrics: dict[str, Any] = {}

    @model_validator(mode="after")
    def validate_not_run_no_score(self) -> "RuntimeTestResult":
        if self.status == TestStatus.NOT_RUN and self.score is not None:
            raise ValueError(
                f"Test '{self.id}': NOT_RUN status cannot have a score"
            )
        return self


class RuntimeGateResult(BaseModel):
    """Gate aggregation result."""
    model_config = ConfigDict(extra="forbid")

    status: TestStatus
    avg_score: float | None = None
    executed_count: int = 0
    pass_count: int = 0
    fail_count: int = 0
    info_count: int = 0
    not_run_count: int = 0
    blockers: list[str] = []


class CalibrationSnapshot(BaseModel):
    """Calibration state at time of test run."""
    model_config = ConfigDict(extra="allow")  # flexible — hardware-dependent fields

    sample_rate: int = 48000
    calibrated_at: str | None = None
    calibration_blocks: list[str] = []
    stale: bool = False


class ReportVersions(BaseModel):
    """Version metadata for reproducibility."""
    model_config = ConfigDict(extra="forbid")

    tests_catalog_version: str
    metrics_catalog_version: str
    patch_pack_version: str
    manifest_version: str
    run_profile_id: str
    analyzer_registry_version: str
    baseline_registry_version: str
    listening_manifest_version: str
    calibration_snapshot_id: str | None = None


# =============================================================================
# RuntimeContext — the assembled, validated runtime state
# =============================================================================

class RuntimeContext:
    """Assembled runtime context from all 10 YAML files + profile resolution."""

    def __init__(
        self,
        catalog: dict,
        metrics: dict,
        pack: dict,
        baselines: dict,
        manifest: dict,
        profiles: dict,
        listening: dict,
        cal_internal: dict,
        cal_ui: dict,
        cal_ur22: dict,
        profile: RunProfile,
        execution_plan: dict,
    ):
        self.catalog = catalog
        self.metrics = metrics
        self.pack = pack
        self.baselines = baselines
        self.manifest = manifest
        self.profiles = profiles
        self.listening = listening
        self.cal_internal = cal_internal
        self.cal_ui = cal_ui
        self.cal_ur22 = cal_ur22
        self.profile = profile
        self.execution_plan = execution_plan

        # Parsed test definitions
        self.test_defs: dict[str, TestDefinition] = {}
        self.health_profiles: dict[str, HealthProfile] = {}
        self.gate_aggregations: dict[str, GateAggregation] = {}

    def get_test(self, test_id: str) -> TestDefinition:
        return self.test_defs[test_id]

    def get_health_profile(self, name: str) -> HealthProfile:
        return self.health_profiles[name]


# =============================================================================
# Error Codes (from Plan A.11)
# =============================================================================

class CatalogError(Exception):
    """Base error for catalog validation."""
    def __init__(self, code: str, message: str):
        self.code = code
        super().__init__(f"[{code}] {message}")


# Parse/Validation errors
E_PARSE_YAML = "E_PARSE_YAML"
E_SCHEMA_INVALID = "E_SCHEMA_INVALID"
E_DUPLICATE_ID = "E_DUPLICATE_ID"
E_UNKNOWN_REFERENCE = "E_UNKNOWN_REFERENCE"
E_INVALID_METRIC_REF = "E_INVALID_METRIC_REF"
E_INVALID_OPERATOR = "E_INVALID_OPERATOR"
E_INVALID_GATE_MAPPING = "E_INVALID_GATE_MAPPING"


# =============================================================================
# YAML Loader + Semantic Validation
# =============================================================================

def _load_yaml(path: str | Path) -> dict:
    """Load and parse a YAML file."""
    p = Path(path)
    if not p.exists():
        raise CatalogError(E_PARSE_YAML, f"File not found: {p}")
    try:
        with open(p) as f:
            return yaml.safe_load(f)
    except yaml.YAMLError as e:
        raise CatalogError(E_PARSE_YAML, f"YAML parse error in {p}: {e}")


def _validate_unique_ids(items: list, id_field: str, context: str) -> None:
    """Validate all IDs are unique."""
    ids = [item[id_field] for item in items if id_field in item]
    seen = set()
    for id_val in ids:
        if id_val in seen:
            raise CatalogError(E_DUPLICATE_ID, f"Duplicate {context} ID: '{id_val}'")
        seen.add(id_val)


def _validate_test_metric_refs(test: dict, metrics_catalog: dict) -> list[str]:
    """Validate all metrics referenced in pass_if/score_if exist in metrics_catalog."""
    errors = []
    metric_names = set(metrics_catalog.get("metrics", {}).keys())
    test_metrics = test.get("metrics", [])

    for m in test_metrics:
        if m not in metric_names:
            errors.append(
                f"Test '{test['id']}' references metric '{m}' "
                f"not in metrics_catalog"
            )
    return errors


def validate_catalog_semantics(catalog: dict, metrics_catalog: dict) -> list[str]:
    """Run all semantic validation checks on the catalog."""
    errors = []

    tests = catalog.get("tests", [])

    # 1. Unique test IDs
    _validate_unique_ids(tests, "id", "test")

    # 2. Health profiles exist
    health_profiles = set(catalog.get("global_audio_health", {}).keys())
    for test in tests:
        hp = test.get("health_profile", "normal")
        if hp not in health_profiles:
            errors.append(
                f"Test '{test['id']}' references health_profile '{hp}' "
                f"which doesn't exist. Available: {health_profiles}"
            )

    # 3. Gates exist
    gates = set(catalog.get("gates", {}).keys())
    for test in tests:
        gate = test.get("gate")
        if gate not in gates:
            errors.append(
                f"Test '{test['id']}' references gate '{gate}' "
                f"which doesn't exist. Available: {gates}"
            )

    # 4. Suites exist
    suites = set(catalog.get("suites", {}).keys())
    for test in tests:
        suite = test.get("suite")
        if suite not in suites:
            errors.append(
                f"Test '{test['id']}' references suite '{suite}' "
                f"which doesn't exist. Available: {suites}"
            )

    # 5. Informational + blocker = error
    for test in tests:
        if test.get("class") == "informational" and test.get("blocker_on_fail"):
            errors.append(
                f"Test '{test['id']}': informational class cannot have blocker_on_fail"
            )

    # 6. Gate aggregation test refs exist
    test_ids = {t["id"] for t in tests}
    for gate_name, gate_agg in catalog.get("gate_aggregation", {}).items():
        if isinstance(gate_agg, dict):
            for list_name in ["hard_tests", "quality_tests", "informational_tests"]:
                for tid in gate_agg.get(list_name, []):
                    if tid not in test_ids:
                        errors.append(
                            f"Gate '{gate_name}' {list_name} references "
                            f"test '{tid}' which doesn't exist"
                        )

    # 7. named_blocker only meaningful for Gate E/premium
    for test in tests:
        nb = test.get("named_blocker")
        if nb and test.get("gate") not in ("E", "premium"):
            errors.append(
                f"Test '{test['id']}': named_blocker '{nb}' is only "
                f"meaningful for Gate E/premium, but test is in gate '{test.get('gate')}'"
            )

    # 9. Metrics in pass_if/score_if must exist in test's metrics[] list
    for test in tests:
        test_metrics = set(test.get("metrics", []))
        if not test_metrics:
            continue
        # Check pass_if conditions
        pass_if = test.get("pass_if", {})
        for cond in pass_if.get("all", []) + pass_if.get("any", []):
            if isinstance(cond, dict):
                m = cond.get("metric", "")
                if m and m not in test_metrics:
                    errors.append(
                        f"Test '{test['id']}' pass_if uses metric '{m}' "
                        f"not listed in metrics[]: {test_metrics}"
                    )
        # Check score_if conditions
        score_if = test.get("score_if", {})
        for branch_name, branch in score_if.items():
            if isinstance(branch, dict):
                for cond in branch.get("all", []) + branch.get("any", []):
                    if isinstance(cond, dict):
                        m = cond.get("metric", "")
                        if m and m not in test_metrics:
                            errors.append(
                                f"Test '{test['id']}' score_if.{branch_name} uses metric '{m}' "
                                f"not listed in metrics[]: {test_metrics}"
                            )

    return errors


def validate_pack_semantics(pack: dict, catalog: dict) -> list[str]:
    """Validate golden patch pack against catalog."""
    errors = []
    test_ids = {t["id"] for t in catalog.get("tests", [])}

    # Check MIDI pattern refs
    midi_ids = set(pack.get("midi_patterns", {}).keys())
    for patch in pack.get("patches", []):
        mid = patch.get("midi_pattern_id")
        if mid not in midi_ids:
            errors.append(
                f"Patch '{patch['id']}' references MIDI pattern '{mid}' "
                f"which doesn't exist"
            )

        # Check test_focus refs
        for tf in patch.get("test_focus", []):
            if tf not in test_ids:
                errors.append(
                    f"Patch '{patch['id']}' test_focus references "
                    f"test '{tf}' which doesn't exist in catalog"
                )

    return errors


def _validate_baselines(baselines: dict, catalog: dict, pack: dict, metrics: dict) -> list[str]:
    """Step 4: Validate baseline registry against catalog+pack+metrics versions."""
    errors = []
    catalog_ver = catalog.get("version", "unknown")
    metrics_ver = metrics.get("version", "unknown")
    for bl in baselines.get("baselines") or []:
        if not isinstance(bl, dict):
            continue
        compat = bl.get("compatibility", {})
        if compat.get("tests_catalog_version") and compat["tests_catalog_version"] != catalog_ver:
            errors.append(
                f"Baseline '{bl.get('patch_id', '?')}': tests_catalog_version "
                f"'{compat['tests_catalog_version']}' != current '{catalog_ver}' — baseline may be stale"
            )
        if compat.get("metrics_catalog_version") and compat["metrics_catalog_version"] != metrics_ver:
            errors.append(
                f"Baseline '{bl.get('patch_id', '?')}': metrics_catalog_version mismatch — baseline may be stale"
            )
    return errors


def _validate_manifest(manifest: dict, catalog: dict, pack: dict) -> list[str]:
    """Step 5: Validate manifest against catalog+pack."""
    errors = []
    test_ids = {t["id"] for t in catalog.get("tests", [])}
    patch_ids = {p["id"] for p in pack.get("patches", [])} if isinstance(pack.get("patches"), list) else set(pack.get("patches", {}).keys())

    # Check execution_plan patch refs
    for entry in manifest.get("execution_plan", []):
        if isinstance(entry, dict):
            pid = entry.get("patch_id")
            if pid and pid not in patch_ids:
                errors.append(f"Manifest execution_plan references patch '{pid}' not in pack")
    return errors


def _validate_profiles(profiles: dict, manifest: dict, catalog: dict) -> list[str]:
    """Step 6: Validate profiles against manifest+catalog."""
    errors = []
    suites = set(catalog.get("suites", {}).keys())
    gates = set(catalog.get("gates", {}).keys())

    raw_profiles = profiles.get("profiles", [])
    if isinstance(raw_profiles, list):
        profile_iter = [(p.get("id", f"index-{i}"), p) for i, p in enumerate(raw_profiles) if isinstance(p, dict)]
    elif isinstance(raw_profiles, dict):
        profile_iter = raw_profiles.items()
    else:
        profile_iter = []
    for prof_id, prof in profile_iter:
        for suite in prof.get("execute_suites", []):
            if suite not in suites:
                errors.append(f"Profile '{prof_id}' references suite '{suite}' not in catalog")
        for gate in prof.get("required_gates", []):
            if gate not in gates:
                errors.append(f"Profile '{prof_id}' references gate '{gate}' not in catalog")
    return errors


def _validate_listening(listening: dict, pack: dict) -> list[str]:
    """Step 7: Validate listening manifest against pack."""
    errors = []
    patch_ids = {p["id"] for p in pack.get("patches", [])} if isinstance(pack.get("patches"), list) else set(pack.get("patches", {}).keys())

    for pid in listening.get("patch_subset", []):
        if pid not in patch_ids:
            errors.append(f"Listening manifest references patch '{pid}' not in pack")
    return errors


def _validate_calibration_ur22(cal_ur22: dict) -> list[str]:
    """Step 10: UR22 calibration invalidation check."""
    errors = []
    valid_if = cal_ur22.get("valid_if", {})
    if valid_if:
        expected_sr = valid_if.get("sample_rate")
        if expected_sr and expected_sr != 48000:
            errors.append(f"UR22 calibration expects sample_rate={expected_sr}, system is 48000")
    if cal_ur22.get("stale"):
        errors.append("UR22 calibration is marked as STALE — recalibrate before release run")
    return errors


def validate_analyzer_registry(metrics_catalog: dict) -> list[str]:
    """Validate metrics_catalog analyzers exist in analyzer_registry."""
    from .analyzer_registry import validate_against_metrics_catalog
    return validate_against_metrics_catalog(metrics_catalog.get("metrics", {}))


def load_all(
    catalog_path: str | Path,
    metrics_path: str | Path,
    pack_path: str | Path,
    baseline_path: str | Path,
    manifest_path: str | Path,
    profiles_path: str | Path,
    listening_path: str | Path,
    cal_internal_path: str | Path,
    cal_ui_path: str | Path,
    cal_ur22_path: str | Path,
    profile_id: str,
) -> RuntimeContext:
    """Load all 10 YAML files, validate, and return RuntimeContext.

    Parser order follows A.2:
    1. tests_catalog → 2. metrics_catalog → 3. pack → 4. baselines →
    5. manifest → 6. profiles → 7. listening → 8-10. calibration
    """
    # Load all YAMLs
    catalog = _load_yaml(catalog_path)
    metrics = _load_yaml(metrics_path)
    pack = _load_yaml(pack_path)
    baselines = _load_yaml(baseline_path)
    manifest = _load_yaml(manifest_path)
    profiles_data = _load_yaml(profiles_path)
    listening = _load_yaml(listening_path)
    cal_int = _load_yaml(cal_internal_path)
    cal_ui = _load_yaml(cal_ui_path)
    cal_ur22 = _load_yaml(cal_ur22_path)

    # Semantic validation (full 10-step cross-validation chain per A.2)
    all_errors = []

    # Step 1-2: Catalog internal + metrics cross-ref
    all_errors.extend(validate_catalog_semantics(catalog, metrics))

    # Step 3: Pack against catalog
    all_errors.extend(validate_pack_semantics(pack, catalog))

    # Step 4: Baselines against catalog+pack+metrics versions
    all_errors.extend(_validate_baselines(baselines, catalog, pack, metrics))

    # Step 5: Manifest against catalog+pack
    all_errors.extend(_validate_manifest(manifest, catalog, pack))

    # Step 6: Profiles against manifest+catalog
    all_errors.extend(_validate_profiles(profiles_data, manifest, catalog))

    # Step 7: Listening against pack
    all_errors.extend(_validate_listening(listening, pack))

    # Analyzer registry integrity
    all_errors.extend(validate_analyzer_registry(metrics))

    # Step 10: UR22 calibration invalidation check
    all_errors.extend(_validate_calibration_ur22(cal_ur22))

    if all_errors:
        raise CatalogError(
            E_SCHEMA_INVALID,
            f"Validation failed with {len(all_errors)} errors:\n"
            + "\n".join(f"  - {e}" for e in all_errors)
        )

    # Resolve profile
    profile = resolve_profile(profiles_data, profile_id)

    # Rule 9: listening suite cannot be required in dev/review tiers
    if profile.tier in ("dev", "review"):
        for suite in profile.execute_suites:
            if suite == "listening":
                raise CatalogError(
                    E_INVALID_GATE_MAPPING,
                    f"Suite 'listening' cannot be required in tier '{profile.tier}' "
                    f"(only allowed in 'release' tier)"
                )

    # Build execution plan
    execution_plan = build_execution_plan(catalog, pack, manifest, profile)

    # Assemble context
    ctx = RuntimeContext(
        catalog=catalog,
        metrics=metrics,
        pack=pack,
        baselines=baselines,
        manifest=manifest,
        profiles=profiles_data,
        listening=listening,
        cal_internal=cal_int,
        cal_ui=cal_ui,
        cal_ur22=cal_ur22,
        profile=profile,
        execution_plan=execution_plan,
    )

    # Parse test definitions into models
    for test_data in catalog.get("tests", []):
        td = TestDefinition.from_yaml(test_data)
        ctx.test_defs[td.id] = td

    # Parse health profiles
    for name, hp_data in catalog.get("global_audio_health", {}).items():
        ctx.health_profiles[name] = HealthProfile(**hp_data)

    # Parse gate aggregations
    for gate_name, ga_data in catalog.get("gate_aggregation", {}).items():
        if isinstance(ga_data, dict):
            # Handle subdomains
            sd_data = ga_data.get("subdomains")
            if sd_data:
                ga_data = dict(ga_data)
                ga_data["subdomains"] = {
                    k: GateSubdomain(**v) for k, v in sd_data.items()
                }
            ctx.gate_aggregations[gate_name] = GateAggregation(**ga_data)

    return ctx


def resolve_profile(profiles_data: dict, profile_id: str) -> RunProfile:
    """Find and parse a run profile by ID."""
    for p in profiles_data.get("profiles", []):
        if p["id"] == profile_id:
            return RunProfile(**p)
    available = [p["id"] for p in profiles_data.get("profiles", [])]
    raise CatalogError(
        E_UNKNOWN_REFERENCE,
        f"Profile '{profile_id}' not found. Available: {available}"
    )


def build_execution_plan(
    catalog: dict, pack: dict, manifest: dict, profile: RunProfile
) -> dict:
    """Build the concrete execution plan from catalog + pack + manifest + profile."""
    plan = {
        "profile_id": profile.id,
        "tier": profile.tier,
        "patches": [],
        "suites": profile.execute_suites,
        "paths": {k: v for k, v in profile.execute_paths.items() if v},
        "gates": profile.required_gates,
    }

    # Resolve which patches to run
    all_patches = {p["id"]: p for p in pack.get("patches", [])}
    for patch_id in profile.execute_patches:
        if patch_id in all_patches:
            for variant_id in profile.execute_variants:
                plan["patches"].append({
                    "patch_id": patch_id,
                    "variant_id": variant_id,
                    "paths": list(plan["paths"].keys()),
                })

    return plan
