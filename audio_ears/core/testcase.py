"""TestCase dataclass — universal test case schema."""
from dataclasses import dataclass, field


@dataclass
class TestCase:
    """Universal test case definition.

    Suites create TestCase instances, the runner executes them:
    setup → stimulus → capture → analyze → threshold check → report.
    """
    name: str                                    # "osc_supersaw_fat_a4"
    suite: str                                   # "oscillators"
    setup: list[dict] = field(default_factory=list)  # [{"param_id": 10, "value": 5}, ...]
    stimulus: str = "note_a4"                    # "note_a4" / "noise_burst" / "chord_cmaj"
    stimulus_note: int = 60                      # MIDI note
    stimulus_velocity: int = 100
    capture: list[str] = field(default_factory=lambda: ["engine", "ur22"])
    analyzers_objective: list[str] = field(default_factory=list)    # ["pitch", "aliasing"]
    analyzers_perceptual: list[str] = field(default_factory=list)   # ["fatness", "harshness"]
    analyzers_musical: list[str] = field(default_factory=list)      # ["unison_behavior"]
    thresholds_ref: str = ""                     # "lead_fat" → target_profiles.yaml
    duration_s: float = 2.0
    tags: list[str] = field(default_factory=list)

    @property
    def full_name(self) -> str:
        return f"{self.suite}/{self.name}"
