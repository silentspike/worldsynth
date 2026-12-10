"""BS.1116 — Critical listening tests for small impairments.

ITU-R BS.1116-3: Methods for the subjective assessment of small impairments
in audio systems. Double-blind triple-stimulus with hidden reference.

This module provides the framework for setting up, running, and analyzing
BS.1116-style listening tests. Actual listening requires human participants.
"""
from dataclasses import dataclass, field
from pathlib import Path
import json


@dataclass
class BS1116Trial:
    """A single BS.1116 trial: reference + 2 stimuli (one is hidden ref)."""
    trial_id: str
    reference_path: str       # known reference
    stimulus_a_path: str      # one of: hidden ref or test item
    stimulus_b_path: str      # the other
    hidden_ref_is_a: bool     # true if A is the hidden reference
    condition: str            # e.g. "filter_svf_vs_ladder"


@dataclass
class BS1116Session:
    """A complete BS.1116 listening session."""
    session_id: str
    listener_id: str
    trials: list[BS1116Trial] = field(default_factory=list)
    responses: list[dict] = field(default_factory=list)

    def add_trial(self, trial: BS1116Trial):
        self.trials.append(trial)

    def record_response(self, trial_id: str, grade_ref: float, grade_a: float, grade_b: float):
        """Record listener grades (1.0-5.0 ITU scale).
        5.0 = imperceptible, 4.0 = perceptible but not annoying, ..., 1.0 = very annoying.
        """
        self.responses.append({
            "trial_id": trial_id,
            "grade_ref": grade_ref,
            "grade_a": grade_a,
            "grade_b": grade_b,
        })

    def save(self, output_dir: Path) -> Path:
        path = output_dir / f"bs1116_{self.session_id}.json"
        path.parent.mkdir(parents=True, exist_ok=True)
        data = {
            "type": "BS.1116",
            "session_id": self.session_id,
            "listener_id": self.listener_id,
            "trial_count": len(self.trials),
            "response_count": len(self.responses),
            "trials": [{"id": t.trial_id, "condition": t.condition} for t in self.trials],
            "responses": self.responses,
        }
        path.write_text(json.dumps(data, indent=2))
        return path


def create_bs1116_session(
    reference_wav: str,
    test_wavs: dict[str, str],
    listener_id: str = "listener_01",
) -> BS1116Session:
    """Create a BS.1116 session from reference + test WAVs.

    Args:
        reference_wav: path to reference audio
        test_wavs: {"condition_name": "path_to_test.wav"}
    """
    import random
    session = BS1116Session(
        session_id=f"bs1116_{random.randint(1000,9999)}",
        listener_id=listener_id,
    )
    for condition, test_path in test_wavs.items():
        hidden_ref_is_a = random.random() > 0.5
        trial = BS1116Trial(
            trial_id=f"trial_{condition}",
            reference_path=reference_wav,
            stimulus_a_path=reference_wav if hidden_ref_is_a else test_path,
            stimulus_b_path=test_path if hidden_ref_is_a else reference_wav,
            hidden_ref_is_a=hidden_ref_is_a,
            condition=condition,
        )
        session.add_trial(trial)
    return session
