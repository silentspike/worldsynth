"""Listener panel management — sessions, statistics, demographics."""
import json
from dataclasses import dataclass, field
from pathlib import Path


@dataclass
class Listener:
    listener_id: str
    experience_level: str = "intermediate"  # novice, intermediate, expert, trained
    age_range: str = ""
    hearing_test: str = "not_tested"  # passed, failed, not_tested
    notes: str = ""


@dataclass
class ListenerPanel:
    """Manage a panel of listeners across multiple sessions."""
    panel_id: str
    listeners: list[Listener] = field(default_factory=list)
    session_results: list[dict] = field(default_factory=list)

    def add_listener(self, listener: Listener):
        self.listeners.append(listener)

    def add_session_result(self, session_path: str):
        """Load and add a BS.1116 or MUSHRA session result."""
        path = Path(session_path)
        if path.exists():
            data = json.loads(path.read_text())
            self.session_results.append(data)

    def summary(self) -> dict:
        """Basic panel statistics."""
        return {
            "panel_id": self.panel_id,
            "listener_count": len(self.listeners),
            "session_count": len(self.session_results),
            "experience_levels": {l.experience_level for l in self.listeners},
        }

    def save(self, output_dir: Path) -> Path:
        path = output_dir / f"panel_{self.panel_id}.json"
        path.parent.mkdir(parents=True, exist_ok=True)
        data = {
            "panel_id": self.panel_id,
            "listeners": [
                {"id": l.listener_id, "experience": l.experience_level,
                 "hearing_test": l.hearing_test}
                for l in self.listeners
            ],
            "session_count": len(self.session_results),
        }
        path.write_text(json.dumps(data, indent=2))
        return path
