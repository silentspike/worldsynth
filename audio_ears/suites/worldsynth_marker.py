"""WorldSynth-specific MarkerEmitter — sync burst with FX bypass.

All param IDs come from fixtures.yaml. NO hardcoded IDs in core.
"""
import json
import time

from ..core.transport import fire_and_forget, send_param_direct


class WorldSynthMarker:
    """MarkerEmitter for WorldSynth: noise burst on dry path."""

    def __init__(self, client, fixture: dict, ws_send=None):
        self.client = client
        self.fixture = fixture
        self.ws_send = ws_send

    def prepare_sync_burst(self) -> None:
        """Set the engine up for the burst: FX out, noise at a low level.

        Done before the capture of the burst starts. Each of these commands
        takes a round trip; sent inside the capture, they pushed the burst
        out of its 0.8 s on a slow link (seven commands at 90 ms each), and
        the calibration had no latency ("Latency=None").
        """
        for param_id in self.fixture.get("fx_bypass_params", []):
            send_param_direct(self.ws_send, param_id, 0.0)
        osc_engine = self.fixture.get("osc_engine", 10)
        osc_level = self.fixture.get("osc_level", 13)
        noise_val = self.fixture.get("wave_noise", 4)
        send_param_direct(self.ws_send, osc_engine, noise_val)
        send_param_direct(self.ws_send, osc_level, 0.3)  # Low level to avoid clipping on monitors
        time.sleep(0.05)

    def fire_sync_burst(self, duration_ms: int = 50) -> None:
        """The burst itself: one note on, one note off.

        Always straight to the engine. The burst is a timing reference: sent
        through the UI it arrives after the cursor animation (about 450 ms,
        more right after the UI has started) and can miss the capture.
        """
        self.ws_send(json.dumps({"cmd": "note_on", "id": 60, "val": 127}))
        time.sleep(duration_ms / 1000)
        self.ws_send(json.dumps({"cmd": "note_off", "id": 60}))
        time.sleep(0.02)

    def emit_sync_burst(self, ws, duration_ms: int = 50) -> None:
        """Play short noise burst with FX bypassed for clean alignment."""
        self.prepare_sync_burst()
        self.fire_sync_burst(duration_ms)

    def restore_after_burst(self, ws) -> None:
        """No-op: test setup re-configures everything after burst."""
        pass
