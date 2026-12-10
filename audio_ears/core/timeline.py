"""Event timeline — determinism logging and verification."""
import json
import time
from dataclasses import dataclass, field, asdict
from pathlib import Path


@dataclass
class TimelineEvent:
    t: float           # absolute timestamp
    action: str        # "set_knob", "note_on", "record_start", etc.
    details: dict = field(default_factory=dict)


class Timeline:
    """Per-test event timeline for determinism tracking."""

    def __init__(self, test_name: str):
        self.test_name = test_name
        self.events: list[TimelineEvent] = []
        self._t0 = time.time()

    def log(self, action: str, **details) -> None:
        self.events.append(TimelineEvent(
            t=round(time.time() - self._t0, 4),
            action=action,
            details=details,
        ))

    @property
    def duration_s(self) -> float:
        return self.events[-1].t if self.events else 0

    def check_determinism(self) -> bool:
        """Verify events are in chronological order."""
        for i in range(1, len(self.events)):
            if self.events[i].t < self.events[i - 1].t:
                return False
        return True

    def save(self, output_dir: Path) -> Path:
        path = output_dir / f"{self.test_name}_timeline.json"
        data = {
            "test": self.test_name,
            "duration_s": self.duration_s,
            "determinism_ok": self.check_determinism(),
            "event_count": len(self.events),
            "events": [asdict(e) for e in self.events],
        }
        path.write_text(json.dumps(data, indent=2))
        return path

    def to_dict(self) -> dict:
        return {
            "test": self.test_name,
            "duration_s": self.duration_s,
            "determinism_ok": self.check_determinism(),
            "events": [asdict(e) for e in self.events],
        }
