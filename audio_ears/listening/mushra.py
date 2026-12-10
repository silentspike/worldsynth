"""MUSHRA — Multi-Stimulus with Hidden Reference and Anchor.

ITU-R BS.1534-3: Method for the subjective assessment of intermediate
quality level of audio systems. Multiple conditions rated 0-100.

This module provides the framework for MUSHRA sessions.
"""
from dataclasses import dataclass, field
from pathlib import Path
import json


@dataclass
class MUSHRATrial:
    """A single MUSHRA trial: reference + multiple conditions (one hidden ref, one anchor)."""
    trial_id: str
    reference_path: str
    conditions: dict[str, str]   # {"label": "path"} — includes hidden_ref and anchor
    anchor_label: str            # which label is the anchor (3.5kHz LP)
    hidden_ref_label: str        # which label is the hidden reference


@dataclass
class MUSHRASession:
    """A complete MUSHRA session."""
    session_id: str
    listener_id: str
    trials: list[MUSHRATrial] = field(default_factory=list)
    responses: list[dict] = field(default_factory=list)

    def add_trial(self, trial: MUSHRATrial):
        self.trials.append(trial)

    def record_response(self, trial_id: str, scores: dict[str, float]):
        """Record listener scores (0-100 per condition).
        100 = excellent, 80 = good, 60 = fair, 40 = poor, 20 = bad.
        """
        self.responses.append({
            "trial_id": trial_id,
            "scores": scores,  # {"label": 0-100}
        })

    def save(self, output_dir: Path) -> Path:
        path = output_dir / f"mushra_{self.session_id}.json"
        path.parent.mkdir(parents=True, exist_ok=True)
        data = {
            "type": "MUSHRA/BS.1534",
            "session_id": self.session_id,
            "listener_id": self.listener_id,
            "trial_count": len(self.trials),
            "response_count": len(self.responses),
            "trials": [
                {"id": t.trial_id, "conditions": list(t.conditions.keys()),
                 "anchor": t.anchor_label}
                for t in self.trials
            ],
            "responses": self.responses,
        }
        path.write_text(json.dumps(data, indent=2))
        return path


def create_mushra_session(
    reference_wav: str,
    test_wavs: dict[str, str],
    anchor_wav: str,
    listener_id: str = "listener_01",
) -> MUSHRASession:
    """Create a MUSHRA session.

    Args:
        reference_wav: path to reference
        test_wavs: {"condition": "path"} — the conditions to rate
        anchor_wav: path to anchor (typically 3.5kHz lowpass of reference)
    """
    import random
    session = MUSHRASession(
        session_id=f"mushra_{random.randint(1000,9999)}",
        listener_id=listener_id,
    )
    # Randomize condition labels
    conditions = {}
    labels = list("ABCDEFGHIJ")[:len(test_wavs) + 2]
    random.shuffle(labels)

    items = list(test_wavs.items())
    # Insert hidden ref and anchor at random positions
    ref_idx = random.randint(0, len(items))
    items.insert(ref_idx, ("__hidden_ref__", reference_wav))
    anc_idx = random.randint(0, len(items))
    items.insert(anc_idx, ("__anchor__", anchor_wav))

    for i, (cond, path) in enumerate(items):
        conditions[labels[i]] = path

    trial = MUSHRATrial(
        trial_id="trial_main",
        reference_path=reference_wav,
        conditions=conditions,
        anchor_label=labels[anc_idx],
        hidden_ref_label=labels[ref_idx],
    )
    session.add_trial(trial)
    return session
