"""Transport adapter — suites speak logical params, adapter resolves to WS or UI.

Suite code NEVER knows testid or param_id. It uses:
    adapter.set_param("filter_cutoff", 1000)
    adapter.note_on(60, 100)

The adapter resolves to the correct transport (raw WS or UI fire_and_forget).
"""
import json
import math
import time


def fire_and_forget(client, action: str, **kwargs) -> None:
    """Send UI command without waiting for response. Cursor moves, no timeout."""
    client._drain_buffer()
    client._seq += 1
    cmd = {"cmd": "ui_test", "action": action, "seq": client._seq, **kwargs}
    client._ws_send(cmd)
    client._event_log.append((time.time(), action, client._seq, kwargs))


# The TestHarness plays a cursor animation (~450 ms) before it applies a
# command; a batch is normally acknowledged within about one second. Commands
# carry absolute values, so resending an unacknowledged batch is safe.
UI_SYNC_ATTEMPT_TIMEOUT_S = 6.0
UI_SYNC_ATTEMPTS = 4


# A parameter of layer B to D is layer * LAYER_STRIDE + its number (WP-499).
LAYER_STRIDE = 1000


def _dedupe_ui_commands(commands: list[dict]) -> list[dict]:
    """Keep only the last command per UI element; preserve first-seen order."""
    latest: dict[tuple, dict] = {}
    for command in commands:
        latest[(command["action"], command.get("testid"))] = command
    return list(latest.values())


class TransportAdapter:
    """Adapter between logical synth params and transport layer.

    Suite says: adapter.set_param("filter_cutoff", 1000)
    Adapter resolves: param_id from fixture → WS set_param command

    For notes: adapter.note_on(60, 100)
    Adapter sends via fire_and_forget (visible cursor) if UI client available,
    otherwise via raw WS.
    """

    def __init__(self, ws_send, client=None, fixture: dict = None):
        """
        ws_send: callable that sends text over raw WS (only for record, ping, etc.)
        client: UITestClient (for ALL user-visible actions: knobs, notes, selects)
        fixture: dict from fixtures.yaml (logical name → param_id)
        """
        self.ws_send = ws_send
        self.client = client
        self.fixture = fixture or {}
        self._param_map: dict[int, str] = {}  # param_id → testid
        self._param_map_built = False
        self._event_log: list[tuple] = []
        self.internal_mode = False  # True = raw WS only, no UI interaction
        self._ui_queue: list[dict] = []  # UI commands not yet applied by the UI
        self._raw_shadow: dict[int, float] = {}  # raw values to re-assert after the UI caught up
        self._point_values: dict[str, float] = {}  # where each dragged point of the UI stands
        self.ui_command_errors: list[str] = []  # UI commands the TestHarness rejected
        self.ui_sync_retries = 0  # batches resent after a missing acknowledgement
        self._ui_layer: int | None = None  # the layer the UI shows (WP-499); None: not known

    def _ui_call(self, description: str, call):
        """Run an acknowledged UI call; resend when no acknowledgement arrives."""
        for attempt in range(1, UI_SYNC_ATTEMPTS + 1):
            try:
                return call()
            except TimeoutError:
                if attempt == UI_SYNC_ATTEMPTS:
                    raise
                self.ui_sync_retries += 1
                print(
                    f"  [ui-sync] WARN no acknowledgement for {description} — "
                    f"resending (attempt {attempt + 1}/{UI_SYNC_ATTEMPTS})"
                )

    def _ui_active(self) -> bool:
        return bool(self.client) and not self.internal_mode

    def show_layer(self, layer: int) -> None:
        """Let the UI show a layer (its tab A to D). What is queued for the
        layer shown before is applied first: the UI runs a batch at once and
        would set it on the new layer."""
        if not self._ui_active():
            return
        self.flush_ui()
        tab = f"radio-layer-{'abcd'[layer]}"
        self._ui_call(f"tab of layer {'ABCD'[layer]}", lambda: self.client.click(testid=tab))
        self._ui_layer = layer

    def _queue_ui(self, action: str, **kwargs) -> None:
        self._ui_queue.append({"action": action, **kwargs})

    def open_ui(self, testid: str) -> None:
        """Click a control of the UI that only opens or shows something (a
        tab, a drawer). Without the UI nothing happens. Such clicks run first
        and one at a time when the queue is flushed: what they open must be
        in the page before the controls in it are set."""
        if self._ui_active():
            self._queue_ui("open", testid=testid)

    def flush_ui(self) -> None:
        """Barrier for UI mode: block until the UI applied every queued command.

        The TestHarness applies a command only after its cursor animation and
        then sends the resulting parameter to the engine on its own connection.
        Without waiting for the acknowledgement those UI-originated changes can
        reach the engine after note_on, or after the recording has started,
        depending on network latency. After the UI has caught up the raw values
        are sent once more, so the engine state is the requested one no matter
        what the UI pushed.
        """
        queue, self._ui_queue = self._ui_queue, []
        shadow, self._raw_shadow = self._raw_shadow, {}
        if not queue and not shadow:
            return
        if self._ui_active() and queue:
            # What opens a view first, one click at a time, each acknowledged
            # by the UI: a drawer opened in the same batch as a button in it
            # was not there yet when the button was clicked.
            for command in _dedupe_ui_commands([c for c in queue if c["action"] == "open"]):
                try:
                    self._ui_call(f"open {command['testid']}", lambda command=command: self.client.click(testid=command["testid"]))
                except Exception as error:
                    if isinstance(error, TimeoutError):
                        raise
                    message = f"open {command['testid']}: {error}"
                    self.ui_command_errors.append(message)
                    print(f"  [ui-sync] WARN UI command rejected — {message}")
            # Selects first: they decide which knobs exist in the DOM.
            selects = _dedupe_ui_commands([c for c in queue if c["action"] == "select"])
            others = _dedupe_ui_commands([c for c in queue if c["action"] not in ("open", "select", "point", "step")])
            points = _dedupe_ui_commands([c for c in queue if c["action"] == "point"])
            for batch in (selects, others):
                if not batch:
                    continue
                result = self._ui_call(
                    f"{len(batch)} UI commands",
                    lambda batch=batch: self.client.run_batch(batch, timeout=UI_SYNC_ATTEMPT_TIMEOUT_S),
                )
                for error in result.get("errors", []):
                    message = (
                        f"{error.get('action')} {error.get('testid')}: {error.get('error')}"
                    )
                    self.ui_command_errors.append(message)
                    print(f"  [ui-sync] WARN UI command rejected — {message}")
            # Points are dragged one after the other: the UI follows one drag at a time.
            for command in points:
                drag = self._drag_of(command)
                if drag is None:
                    continue
                try:
                    self._ui_call(
                        f"drag of {command['testid']}",
                        lambda drag=drag: self.client.draw(drag["points"], testid=drag["testid"]),
                    )
                except Exception as error:  # the harness rejected it (element not found)
                    if isinstance(error, TimeoutError):
                        raise
                    self._point_values.pop(command["testid"], None)
                    message = f"draw {command['testid']}: {error}"
                    self.ui_command_errors.append(message)
                    print(f"  [ui-sync] WARN UI command rejected — {message}")
            # Steps of the step LFO: each cell pressed at the height of its
            # value (#527), after the clicks that opened their drawer.
            for command in _dedupe_ui_commands([c for c in queue if c["action"] == "step"]):
                y = min(0.999, max(0.001, 1.0 - float(command["value"])))
                try:
                    self._ui_call(
                        f"step {command['testid']}",
                        lambda command=command, y=y: self.client.draw([[0.5, y], [0.5, y]], testid=command["testid"]),
                    )
                except Exception as error:  # the harness rejected it (cell not shown)
                    if isinstance(error, TimeoutError):
                        raise
                    message = f"step {command['testid']}: {error}"
                    self.ui_command_errors.append(message)
                    print(f"  [ui-sync] WARN UI command rejected — {message}")
        for param_id, value in shadow.items():
            self.ws_send(json.dumps({"cmd": "set_param", "id": param_id, "val": value}))
        time.sleep(0.05)

    def _drag_of(self, command: dict) -> dict | None:
        """The drag that takes a point of the UI from where it stands to `value`.

        A point (those of the EQ) is not turned but dragged: pressed in its
        middle and moved by so many of its own heights. The fixture says how
        many for a unit of the value, and within which distance of its rest
        the UI puts it on the rest itself.
        """
        spec = self.fixture.get("ui_points", {}).get(command["param_id"])
        if spec is None:
            return None
        rest = float(spec.get("rest", 0.0))
        low, high = spec.get("range", (-math.inf, math.inf))
        value = min(float(high), max(float(low), float(command["value"])))
        if abs(value - rest) < float(spec.get("snap", 0.0)):
            value = rest
        at = self._point_values.get(command["testid"], rest)
        self._point_values[command["testid"]] = value
        if value == at:
            return None
        travel = (value - at) * float(spec["heights_per_unit"])
        return {"testid": command["testid"], "points": [[0.5, 0.5], [0.5, 0.5 + 0.5 * travel], [0.5, 0.5 + travel]]}

    def build_param_map(self) -> None:
        """Build param_id → testid mapping from fixture config. No get_layout, no WS.

        Uses static mapping from fixtures.yaml ui_knobs section.
        get_layout() is NEVER called during tests — it uses _send_and_wait which hangs.
        """
        if self._param_map_built:
            return
        # Static mapping from fixture — no WS call needed
        ui_knobs = self.fixture.get("ui_knobs", {})
        for param_id, testid in ui_knobs.items():
            self._param_map[int(param_id)] = testid
        self._param_map_built = True
        print(f"  [param-map] {len(self._param_map)} static knob mappings from fixture")

    def set_param(self, name_or_id, value) -> None:
        """Set a synth parameter. UI-first: hand moves to knob, turns it.

        1. Resolve logical name → param_id (via fixture)
        2. Look up testid in param_map
        3. Queue the UI command (visible cursor); flush_ui() waits for the UI
        4. Always send raw WS as well; flush_ui() re-asserts it afterwards
        """
        if isinstance(name_or_id, str):
            param_id = self.fixture.get(name_or_id)
            if param_id is None:
                raise KeyError(f"Unknown param '{name_or_id}' — not in fixture")
        else:
            param_id = int(name_or_id)
        # A parameter of layer B to D is layer * 1000 + its number in the
        # layer (WP-499). The UI shows one layer: its tab is chosen first,
        # and the control is the layer's own number.
        layer, ui_id = divmod(param_id, LAYER_STRIDE)
        if self._ui_active() and layer != (self._ui_layer if self._ui_layer is not None else -1):
            self.show_layer(layer)

        # Internal mode: raw WS only, no UI interaction
        if self.internal_mode:
            self.ws_send(json.dumps({"cmd": "set_param", "id": param_id, "val": value}))
            time.sleep(0.02)
        else:
            # UI-first: route through TestHarness (visible cursor)
            ui_waveforms = self.fixture.get("ui_waveform_selects", {})
            # UI Selects (dropdowns): show cursor on dropdown, but ALSO send raw WS
            ui_selects = self.fixture.get("ui_selects", {})
            if (
                ui_id in ui_waveforms
                and self.client
                and isinstance(value, (int, float))
                and 0 <= float(value) <= 5
            ):
                sel = ui_waveforms[ui_id]
                val_idx = int(value)
                val_names = sel.get("values", [])
                val_str = val_names[val_idx] if val_idx < len(val_names) else str(val_idx)
                self._queue_ui("select", testid=sel["testid"], value=val_str)
                self._raw_shadow[param_id] = value
                self.ws_send(json.dumps({"cmd": "set_param", "id": param_id, "val": value}))
                time.sleep(0.02)
            elif ui_id in ui_selects and self.client:
                sel = ui_selects[ui_id]
                tid = sel["testid"]
                val_idx = int(value)
                val_names = sel.get("values", [])
                val_str = val_names[val_idx] if val_idx < len(val_names) else str(val_idx)
                self._queue_ui("select", testid=tid, value=val_str)
                self._raw_shadow[param_id] = value
                # ALSO send raw WS to ensure engine gets it
                self.ws_send(json.dumps({"cmd": "set_param", "id": param_id, "val": value}))
                time.sleep(0.02)
            elif ui_id in self.fixture.get("ui_step_cells", {}) and self.client:
                # A step of the step LFO: its cell pressed at the height of the value (#527).
                self._queue_ui("step", testid=self.fixture["ui_step_cells"][ui_id], value=float(value))
                self._raw_shadow[param_id] = value
                self.ws_send(json.dumps({"cmd": "set_param", "id": param_id, "val": value}))
                time.sleep(0.02)
            elif ui_id in self.fixture.get("ui_points", {}) and self.client:
                # A point that is dragged: the drag is worked out when the
                # queue is flushed, from where the point stands then.
                point = self.fixture["ui_points"][ui_id]
                self._queue_ui("point", testid=point["testid"], param_id=ui_id, value=float(value))
                self._raw_shadow[param_id] = value
                self.ws_send(json.dumps({"cmd": "set_param", "id": param_id, "val": value}))
                time.sleep(0.02)
            else:
                # Knobs: show cursor + ALSO raw WS to guarantee engine gets the value
                tid = self._param_map.get(ui_id)
                if tid and self.client:
                    self._queue_ui("set_knob", testid=tid, value=value)
                # ALWAYS send raw WS as well; flush_ui() re-asserts it after the UI caught up
                self._raw_shadow[param_id] = value
                self.ws_send(json.dumps({"cmd": "set_param", "id": param_id, "val": value}))
                time.sleep(0.02)

        self._event_log.append((time.time(), "set_param", param_id, value))

    def set_params(self, **kwargs) -> None:
        """Set multiple params at once. Example: adapter.set_params(filter_cutoff=1000, filter_resonance=0.5)"""
        for name, value in kwargs.items():
            self.set_param(name, value)
        self.flush_ui()
        time.sleep(0.02)

    def setup(self, params: list[tuple] | dict) -> None:
        """Batch setup. Accepts list of (name_or_id, value) or dict."""
        if isinstance(params, dict):
            for name, value in params.items():
                self.set_param(name, value)
        else:
            for name_or_id, value in params:
                self.set_param(name_or_id, value)
        self.flush_ui()
        time.sleep(0.05)

    def _note(self, action: str, note: int, velocity: int | None = None) -> None:
        """One note, one way: through the UI where the UI is the path, else straight to the engine.

        Until WP-487 a note on the UI path went both ways. The UI sends what
        it is told to play to the engine itself, so every key was struck
        twice a few milliseconds apart, and the second strike began the note
        again: the envelope of a note was 5 % off what it is on the engine
        alone.
        """
        if self.client and not self.internal_mode:
            if velocity is None:
                fire_and_forget(self.client, action, note=int(note))
            else:
                fire_and_forget(self.client, action, note=int(note), velocity=velocity)
        elif velocity is None:
            self.ws_send(json.dumps({"cmd": action, "id": int(note)}))
        else:
            self.ws_send(json.dumps({"cmd": action, "id": int(note), "val": velocity}))

    def note_on(self, note: int, velocity: int = 100) -> None:
        """Play a note (see _note). The UI has caught up with the controls before."""
        self.flush_ui()
        self._note("note_on", note, velocity)
        self._event_log.append((time.time(), "note_on", note, velocity))
        time.sleep(0.02)

    def note_off(self, note: int) -> None:
        """Let a note go (see _note)."""
        self._note("note_off", note)
        self._event_log.append((time.time(), "note_off", note, 0))
        time.sleep(0.02)

    def note_on_many(self, notes, velocity: int = 100, settle_s: float = 0.005) -> None:
        """Play a chord with minimal inter-note skew.

        This is for true simultaneous-chord tests. Notes are dispatched in a
        tight burst instead of the normal per-note helper, which intentionally
        sleeps for UI-visible single-note interaction.
        """
        self.flush_ui()
        notes = [int(n) for n in notes]
        if notes and not (self.client and not self.internal_mode):
            # Straight to the engine: one message, every note in the same
            # block (ws_server notes_on, #513). As single notes a few
            # milliseconds apart the partials they share met in another
            # phase every time, and a chord sounded different each take.
            self.ws_send(json.dumps({"cmd": "notes_on", "notes": notes, "val": velocity}))
        elif len(notes) > 1:
            # Through the UI as well: its harness strikes the chord as one
            # message. Key by key the UI sent each note on its own, and the
            # notes of a chord began in different blocks.
            fire_and_forget(self.client, "chord", notes=notes, velocity=velocity)
        else:
            for note in notes:
                self._note("note_on", note, velocity)
        for note in notes:
            self._event_log.append((time.time(), "note_on_many", note, velocity))
        if notes:
            time.sleep(settle_s)

    def note_off_many(self, notes, settle_s: float = 0.005) -> None:
        """Release a chord with minimal inter-note skew."""
        notes = [int(n) for n in notes]
        if notes and not (self.client and not self.internal_mode):
            self.ws_send(json.dumps({"cmd": "notes_off", "notes": notes}))
        elif len(notes) > 1:
            fire_and_forget(self.client, "chord_off", notes=notes)
        else:
            for note in notes:
                self._note("note_off", note)
        for note in notes:
            self._event_log.append((time.time(), "note_off_many", note, 0))
        if notes:
            time.sleep(settle_s)

    def play_plan(self, groups) -> bool:
        """Hand the engine a take's notes at once, each at its time from one
        base (ws_server notes_plan): `groups` of (kind "on"/"off",
        seconds, velocity, notes). Sent in real time, every note after the
        first landed in a block of its own each take. Through the UI its
        harness hands the plan to the engine (once, not as well raw)."""
        self.flush_ui()
        events = [{"ms": round(t_s * 1000.0, 3), "on": kind == "on", "notes": [int(n) for n in notes], "val": velocity}
                  for kind, t_s, velocity, notes in groups]
        if self.client and not self.internal_mode:
            fire_and_forget(self.client, "notes_plan", events=events)
        else:
            self.ws_send(json.dumps({"cmd": "notes_plan", "events": events}))
        for kind, t_s, velocity, notes in groups:
            for note in notes:
                self._event_log.append((time.time() + t_s, f"plan_{kind}", int(note), velocity))
        return True

    def fx_bypass(self) -> None:
        """Bypass all FX (from fixture config)."""
        for pid in self.fixture.get("fx_bypass_params", []):
            self.ws_send(json.dumps({"cmd": "set_param", "id": pid, "val": 0.0}))
        time.sleep(0.02)

    def reset(self) -> None:
        """Reset synth state.

        In UI mode we also exercise the visible INIT path, but still send the
        engine reset command to keep the synth state deterministic.
        """
        if self.client and not self.internal_mode:
            self.init_preset()
        self.ws_send(json.dumps({"cmd": "reset"}))
        self._point_values.clear()  # the UI takes over the state of the engine: every point at rest
        if self._ui_active() and self._ui_layer not in (None, 0):
            self.show_layer(0)
        self._event_log.append((time.time(), "reset", 0, 0))
        time.sleep(0.3)

    def init_preset(self) -> None:
        """Click INIT button — resets ALL params to clean default. Full FX isolation."""
        if self.client:
            # Wait for the acknowledgement: the UI sends loadPreset only after its
            # cursor animation. Fired blindly, the preset load can arrive after
            # the parameters that follow and wipe them.
            self.flush_ui()
            self._ui_call("INIT click", lambda: self.client.click(testid="btn-header-init"))
            time.sleep(0.3)  # engine applies the preset (~100 params)
        self._event_log.append((time.time(), "init_preset", 0, 0))

    def silence(self) -> None:
        """Kill all voices + set oscillators to silence.

        Sends midi_panic first (CC120 All Sound Off + CC123 All Notes Off
        on all 16 channels) to immediately free all active voices,
        then sets oscillator levels to 0.
        """
        self.ws_send(json.dumps({"cmd": "midi_panic"}))
        time.sleep(0.05)
        for param_id, value in self.fixture.get("silence_setup", []):
            self.ws_send(json.dumps({"cmd": "set_param", "id": param_id, "val": value}))
        time.sleep(0.05)

    def sine_ref(self) -> None:
        """Set up sine reference signal (from fixture config)."""
        for param_id, value in self.fixture.get("sine_ref_setup", []):
            self.ws_send(json.dumps({"cmd": "set_param", "id": param_id, "val": value}))
        time.sleep(0.05)


# Legacy compatibility — direct functions for existing code
def send_param_direct(ws_send_fn, param_id: int, value) -> None:
    """Send param directly via raw WS. Fast, no cursor animation."""
    ws_send_fn(json.dumps({"cmd": "set_param", "id": param_id, "val": value}))


def note_on_ui(client, note: int, velocity: int = 100, delay: float = 0.02) -> None:
    """Play note via UI with visible cursor."""
    fire_and_forget(client, "note_on", note=note, velocity=velocity)
    time.sleep(delay)


def note_off_ui(client, note: int, delay: float = 0.02) -> None:
    """Stop note via UI with visible cursor."""
    fire_and_forget(client, "note_off", note=note)
    time.sleep(delay)
