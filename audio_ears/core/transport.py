"""Transport adapter — suites speak logical params, adapter resolves to WS or UI.

Suite code NEVER knows testid or param_id. It uses:
    adapter.set_param("filter_cutoff", 1000)
    adapter.note_on(60, 100)

The adapter resolves to the correct transport: raw WS on the internal path,
the controls of the UI on the UI path.

On the UI path a value goes to its control ALONE, and is then read back from
the engine (`flush_ui`). Nothing with a control is sent past it, not even
the exact value afterwards: it used to be sent straight before and after the
control as well, and a control wired to the wrong parameter changed nothing
in any suite. Where the steps of a control do not meet the value asked for,
the test calculates with what the engine holds (`held`). What went through
the controls, what has none and what a control did not set is counted in
`ledger` (core/ui_ledger.py).
"""
import itertools
import json
import math
import os
import subprocess
import threading
import time
from dataclasses import dataclass, field, replace

from . import fx_order, matrix
from .arrivals import COURSE_GAP_S, Arrivals, behind, caught_up
from .capture import LoopLost, lost_to_the_loop
from .machine import Machine
from .overall import NOT_MEASURED
from .ui_ledger import UiLedger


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
LAYER_COUNT = 4

# How long the engine may take to hold what a control sent, and the UI to show
# what the engine holds. Both are a message away (a few ms); a busy machine
# needs longer, and nothing is measured while this waits.
READ_BACK_S = 2.0
READ_AGAIN_S = 0.03
UI_FOLLOWS_S = 2.0

# What lies between two values at the least, on either path. Two that a suite
# sets in a row are two to the engine: without it the window got them in one
# moment, and a jump up and back was none.
AFTER_A_VALUE_S = 0.02

# The engine's numbers travel as JSON with 17 digits; this is the rounding on the way.
READ_BACK_REL = 1e-6

# What a command of a suite may do to every value at once: what was set before is gone.
REPLACES_THE_SOUND = {"reset", "preset_load"}

# These leave every parameter where it is: what a control moved beside its own is still told apart after them. Any other
# command (a scene, a MIDI controller) may set parameters of its own accord.
LEAVES_THE_PARAMETERS = {"scene_save", "preset_save", "tuning_load", "tuning_off", "mseg_set", "seq_set", "audio_in_file", "pitch_bend",
                         "notes_plan"}

# What a suite asks or plays without changing what a control stands for: no
# need to let the controls catch up first. Everything else (a preset, a scene,
# a tuning) may read or replace values, so the waiting ones go first.
PASSES_THE_CONTROLS = {"ping", "metering", "sync_params", "ui_test", "engine_info", "state", "note_off", "notes_off"}


@dataclass
class Control:
    """The control of the UI a value goes to."""
    kind: str  # "select", "toggle", "choice" (a row of buttons, one for each value), "knob", "point", "step", "order"
    testid: str
    values: list = field(default_factory=list)  # select: the text of each value
    spec: dict = field(default_factory=dict)    # point, and what is in a panel: its entry in the fixture
    panel: str | None = None                    # what has to be open for it to be there
    via: tuple[str, ...] = ()                   # the tabs or the button that show it, as the walk of the window found them


@dataclass
class Want:
    """A value that waits for its control."""
    param_id: int   # the engine's number, layer included
    number: int     # the number within its layer
    value: float
    control: Control
    takes: tuple[str, ...] = ()  # the recordings it was moved in, or that began while its move was not compared yet
    moved: bool = False      # already set by its control, while something sounded; still to be read back


@dataclass
class Course:
    """What was sent to one control during one recording, and what went to it afterwards."""
    before: float | None  # what the engine held when it began
    sent: list[tuple[float, float]] = field(default_factory=list)  # (time.monotonic(), value)
    # A sweep can go on when the recording is over. These are not judged, and have to be known: what the engine holds just
    # after the end may be one of them.
    after: list[tuple[float, float]] = field(default_factory=list)

# Rows of tabs: one of a row is open, and a click on it opens it whatever is open now.
TABS = ("tab-", "radio-", "btn-mseg-tab-", "btn-header-keys", "btn-header-seq", "btn-header-arp", "btn-header-chord", "btn-header-voice",
        "btn-header-osc-view", "btn-header-neural-view", "btn-wavetable-key-")


def _beside(control: Control) -> tuple:
    """What a control sets beside its own parameter as a player expects it to. What it `moves` comes back to what the
    suite had set; what it `leads` stays where it brings it: the values of the scenes, by the place between them."""
    return (*control.spec.get("moves", ()), *control.spec.get("leads", ()))


def _choice(choices: dict, value: float) -> str | None:
    """What stands for this value in a row or a list: 1/3 is written as 0.333333 in the table."""
    return next((what for key, what in choices.items() if abs(float(key) - value) <= 1e-5), None)


DRAGGED = ("point", "step", "order")


class NotSet(Exception):
    """A control did not do what it was told; says why."""


class NotHeld(RuntimeError):
    """The engine was sent a value twice and holds another: what it plays is not the sound that was asked for."""


def _engine_layer(layer: int) -> dict[int, float]:
    from .ws import engine_layer_values
    return engine_layer_values(layer)


def _engine_defaults() -> dict[int, float]:
    from .engine_defaults import engine_defaults
    return engine_defaults()


def _engine_ranges() -> dict[int, tuple[float, float]]:
    from .engine_defaults import engine_ranges
    return engine_ranges()


class TransportAdapter:
    """Adapter between logical synth params and transport layer.

    Suite says: adapter.set_param("filter_cutoff", 1000)
    Adapter resolves: param_id from fixture → WS set_param command

    For notes: adapter.note_on(60, 100)
    Adapter sends via fire_and_forget (visible cursor) if UI client available,
    otherwise via raw WS.
    """

    def __init__(self, ws_send, client=None, fixture: dict = None, read_layer=None, arrivals=None, defaults=None, machine=None, ranges=None):
        """
        ws_send: callable that sends text over raw WS (only for record, ping, etc.)
        client: UITestClient (for ALL user-visible actions: knobs, notes, selects)
        fixture: dict from fixtures.yaml (logical name → param_id)
        read_layer: layer → {number: value} as the engine holds them (tests give their own)
        arrivals: hears what the engine is told during a recording (core/arrivals.py)
        defaults: → {param_id: value}, what the engine has to hold after INIT (core/engine_defaults.py)
        machine: says whether the machine ran during a recording (core/machine.py)
        ranges: → {number: (min, max)}, what the engine takes of a parameter (core/engine_defaults.py)
        """
        self.ledger = UiLedger()
        self.ui_asked = False  # the run wants this pass through the UI, whatever a suite switches off
        self._ask_layer = read_layer or _engine_layer
        self._lock = threading.RLock()  # a recording is started from a thread of its own
        self._held: set[int] = set()  # keys down
        self._take_until = 0.0  # time.monotonic() at which the running recording ends
        self._plan_until = 0.0  # and the last event of a plan of notes
        self._take_id: str | None = None
        self._wants: dict[int, Want] = {}  # values that wait for their control
        self._values: dict[int, float] = {}  # what the engine holds of what was set, as read back
        self._past_the_window: set[int] = set()  # those of them that went to the engine past the window
        self._arrivals = arrivals or Arrivals()
        self._machine = machine or Machine()
        self._watched: list[tuple[str, float, float]] = []  # (recording, its begin, its end)
        # Set where the suites run on another machine than the window (scripts/suites-on-appliance.sh start --ui).
        self._window_elsewhere = bool(os.environ.get("WORLDSYNTH_WINDOW_ELSEWHERE"))
        self._courses: dict[tuple[str, int], Course] = {}  # (recording, param_id) → what was sent to its control in it
        self._movers: dict[int, Want] = {}  # param_id → its last move while something sounded, until all of them are compared
        self._stood: dict[int, float] = {}  # param_id → what the engine held before the first of them
        self._defaults = defaults or _engine_defaults
        self._ranges = ranges or _engine_ranges
        self._opens: list[str] = []  # what to click open first
        self._routes: dict[tuple[int, int], dict[int, float]] = {}  # (layer, slot of the matrix) → what is asked of it (core/matrix.py)
        self._routes_proved: set[tuple[int, int, str | None]] = set()  # (layer, slot, cell) that brought its route
        self._proved: set[tuple[int, str]] = set()  # (param_id, testid): brought a value the engine did not hold, and moved nothing else
        self._shown: tuple[str, ...] = ()  # the tabs clicked last for a control behind them
        self._names: dict[int, str] = {}
        self.ws_send = ws_send
        self.client = client
        self.fixture = fixture or {}
        self._param_map: dict[int, str] = {}  # param_id → testid
        self._param_map_built = False
        self._event_log: list[tuple] = []
        self._internal_mode = False
        self.window_only = False  # the rerun of a suite through the window: its direct recordings are made already
        self.ui_sync_retries = 0  # batches resent after a missing acknowledgement
        self._ui_layer: int | None = None  # the layer the UI shows (WP-499); None: not known

    @property
    def internal_mode(self) -> bool:
        """True = raw WS only, no UI interaction. What waits for its control is set by it before the UI is left."""
        return self._internal_mode

    @internal_mode.setter
    def internal_mode(self, on: bool) -> None:
        if on and not self._internal_mode:
            self.flush_ui()
            self._compare_moved()
            self._wants.clear()
            self._routes.clear()
            self._opens.clear()
            self._movers.clear()
        self._internal_mode = bool(on)

    @property
    def ui_command_errors(self) -> list[str]:
        """What the controls did not set in this run."""
        return self.ledger.errors

    # ── what goes straight to the engine ─────────────────────────────

    @property
    def ws_send(self):
        """Sends a command of a suite to the engine. The suites record, load and
        set through it: the adapter reads along, to know when something is
        played or recorded. On the UI path a `set_param` goes by its control
        like any other value, and a command the UI was not asked for is counted."""
        return self._send_watched

    @ws_send.setter
    def ws_send(self, send) -> None:
        self._send = send

    def _direct(self, param_id: int, value) -> None:
        if self._stood:
            self._stood.pop(self._own_id(*divmod(param_id, LAYER_STRIDE)), None)  # no control moved it
        self._send(json.dumps({"cmd": "set_param", "id": param_id, "val": value}))

    def _send_watched(self, text: str) -> None:
        try:
            message = json.loads(text)
        except (TypeError, ValueError):
            message = None
        command = message.get("cmd") if isinstance(message, dict) else None
        if command is None or command in PASSES_THE_CONTROLS:
            if command in ("note_off", "notes_off"):
                self._held -= {int(note) for note in message.get("notes", [message.get("id", -1)])}
            self._send(text)
            return
        with self._lock:
            if command == "set_param":
                self.set_param(int(message["id"]), message["val"])
                return
            self.flush_ui()
            if command == "record":
                self._take_id = str(message.get("id_str") or "")
                if self._ui_active():
                    self._machine.start()
                self._take_until = time.monotonic() + float(message.get("val") or 0.0)
                if self._ui_active():
                    self._watched.append((self._take_id, time.monotonic(), self._take_until))
                    self._arrivals.start()
                    if not self._movers:
                        # Before the recording: in it nothing is waited for.
                        self._stood = self._read_layers(range(LAYER_COUNT))
                    self.ledger.take(self._take_id)
                    for want in self._wants.values():  # moved under a note that is still held: nothing else waits here
                        want.takes = (*want.takes, self._take_id)
            elif command == "midi_panic":
                self._held.clear()
                self._plan_until = 0.0
            else:
                if command in ("note_on", "notes_on"):
                    self._held |= {int(note) for note in message.get("notes", [message.get("id", -1)])}
                elif command not in REPLACES_THE_SOUND | LEAVES_THE_PARAMETERS:
                    self._stood = {}  # what a control moved beside its own is not told apart any more
                if command in REPLACES_THE_SOUND:
                    self._forget()
                if self._ui_active():
                    self.ledger.only_direct(f"command {command}", "sent by the suite itself")
            self._send(text)

    def _forget(self) -> None:
        """Every value is replaced now: nothing waits, sounds or is known any more. Called before the engine is told."""
        self._compare_moved()
        self._held.clear()
        self._take_until = self._plan_until = 0.0
        self._wants.clear()
        self._routes.clear()
        self._opens.clear()
        self._values.clear()
        self._past_the_window.clear()
        self._courses.clear()
        self._movers.clear()
        self._stood = {}
        self._arrivals.forget()
        self.ledger.reset()

    def _in_take(self) -> bool:
        return time.monotonic() < self._take_until

    def _live(self) -> bool:
        """Something sounds or is recorded: a control tried now, and turned away first, would be heard."""
        return bool(self._held) or self._in_take() or time.monotonic() < self._plan_until

    def name_of(self, param_id: int) -> str:
        """The name a parameter has in the fixture, for what is reported of it."""
        if not self._names:
            for name, number in self.fixture.items():
                # The fixture keeps other numbers as well (the values of selects).
                if isinstance(number, int) and not isinstance(number, bool) and number >= 5 and not name.startswith(("engine_", "wave_")):
                    self._names.setdefault(number, name)
        layer, number = divmod(param_id, LAYER_STRIDE)
        name = self._names.get(number)
        text = f"{name} ({number})" if name else f"parameter {number}"
        return f"{text} of layer {'ABCD'[layer]}" if layer else text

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

    def _read_layer(self, layer: int) -> dict[int, float]:
        """What the engine holds for a layer. A read changes nothing: without an answer it is asked again, and counted."""
        for attempt in range(1, UI_SYNC_ATTEMPTS + 1):
            try:
                return self._ask_layer(layer)
            except TimeoutError as e:
                if attempt == UI_SYNC_ATTEMPTS:
                    raise
                self.ui_sync_retries += 1
                print(f"  [ui-sync] WARN {e} — asking again (attempt {attempt + 1}/{UI_SYNC_ATTEMPTS})")
        raise AssertionError("unreachable")

    def _own_id(self, layer: int, number: int) -> int:
        """Under which number a value read with a layer is kept: what the layers share is layer A's."""
        return number if self._is_shared(layer, number) else layer * LAYER_STRIDE + number

    def _read_layers(self, layers) -> dict[int, float]:
        return {self._own_id(layer, number): value for layer in sorted(layers, reverse=True) for number, value in self._read_layer(layer).items()}

    def _ui_active(self) -> bool:
        return bool(self.client) and not self.internal_mode

    def show_layer(self, layer: int) -> None:
        """Let the UI show a layer (its tab A to D). What is queued for the
        layer shown before is applied first: the UI runs a batch at once and
        would set it on the new layer."""
        if not self._ui_active():
            return
        self.flush_ui()
        self._show(layer)

    def _show(self, layer: int) -> None:
        tab = f"radio-layer-{'abcd'[layer]}"
        self._ui_call(f"tab of layer {'ABCD'[layer]}", lambda: self.client.click(testid=tab, instant=True))
        self._ui_layer = layer

    def open_ui(self, testid: str) -> None:
        """Click a control of the UI that only opens or shows something (a
        tab, a drawer). Without the UI nothing happens. Such clicks run first
        and one at a time when the UI catches up: what they open must be in
        the page before the controls in it are set."""
        if self._ui_active() and testid not in self._opens:
            self._opens.append(testid)

    def flush_ui(self) -> None:
        """Let every waiting value go through its control, and read it back from the engine.

        Nothing happens while something sounds or is recorded: the values set
        meanwhile went by their controls already (`_move`), and are proved
        when it is quiet. A control that does not set its parameter is
        entered in `ledger` as failed, which is a failure of the tests
        recorded next. Nothing is corrected past the control.
        """
        with self._lock:
            if not self._ui_active() or self._live() or not (self._wants or self._routes or self._opens):
                return
            wants, self._wants = list(self._wants.values()), {}
            routes, self._routes = self._routes, {}
            opens, self._opens = self._opens, []
            lost = self._look_at_moves(wants)
            wants = [want for want in wants if want not in lost]
            for testid in opens:
                try:
                    self._click(testid)
                except NotSet as error:
                    self.ledger.fail(f"open {testid}", f"open {testid}: {error}")
            for layer in dict.fromkeys([*(want.param_id // LAYER_STRIDE for want in wants), *(layer for layer, _slot in routes)]):
                if layer != (self._ui_layer or 0):
                    self._show(layer)
                if here := [want for want in wants if want.param_id // LAYER_STRIDE == layer]:
                    self._through_controls(layer, here)
                if slots := {slot: asked for (of, slot), asked in routes.items() if of == layer}:
                    matrix.work(self, layer, slots)
            self._arrivals.forget()

    def held(self, name_or_id) -> float:
        """What the engine holds of a parameter that was set: the value a test has to calculate with. On the UI
        path a control with steps may leave it a little off what was asked for; else it is what was asked for."""
        param_id = self._number_of(name_or_id)
        self.flush_ui()
        if param_id not in self._values:
            layer, number = divmod(param_id, LAYER_STRIDE)
            return self._read_layer(layer)[number]
        return self._values[param_id]

    def ready(self) -> list[str]:
        """What was set is in the engine: for a suite to call before it starts a recording with a clock of its own.

        On the UI path every waiting value goes through its control now, not
        in the recording's first seconds, and is read back there. On the other
        path, and for what has no control, each value went out once, without
        an answer, and one that was lost made a take other from its first
        sample: what the engine does not hold is sent again. Returns a line
        for each of those. Raises NotHeld when the engine does not take one
        the second time either.
        """
        self.flush_ui()
        with self._lock:
            lost = self._not_held()
            for param_id in lost:
                self._direct(param_id, self._values[param_id])
            if not lost:
                return []
            time.sleep(0.1)
            if still := self._not_held():
                raise NotHeld("the engine does not hold what was set, sent twice: "
                              + ", ".join(f"{self.name_of(param_id)} is at {held:g}, not {self._values[param_id]:g}" for param_id, held in still.items()))
            return [f"{self.name_of(param_id)} was at {held:g}, not {self._values[param_id]:g}; sent again" for param_id, held in lost.items()]

    def _not_held(self) -> dict[int, float]:
        """{param_id: what the engine holds} where that is not what was sent to it since the last reset."""
        sent = {param_id: value for param_id, value in self._values.items() if not self._ui_active() or param_id in self._past_the_window}
        held = {layer * LAYER_STRIDE + number: value for layer in sorted({param_id // LAYER_STRIDE for param_id in sent})
                for number, value in self._read_layer(layer).items()}
        return {param_id: held.get(param_id, math.nan) for param_id, value in sent.items()
                if not abs(held.get(param_id, math.nan) - value) <= READ_BACK_REL * max(1.0, abs(value))}

    def finish_ui(self) -> None:
        """The last values of a suite go through their controls as well. A key
        still down, or a recording that runs on, ends here: nothing is measured any more."""
        with self._lock:
            self._held.clear()
            self._take_until = self._plan_until = 0.0
            self.flush_ui()

    def spoilt(self) -> dict[str, str]:
        """The recordings since the last call that are no measurement, and why: through the window, that this machine
        did not run, or the window, here or on another machine, stood still or was behind on a course; and on any
        path, that the UR22 recorder had stopped."""
        watched, self._watched = self._watched, []
        why = {**lost_to_the_loop(), **self.ledger.take_invalid()}
        if not watched:
            return why
        since = time.time() - time.monotonic()
        gaps = [(due - since, came - since) for due, came in self._ui_call("the beat of the page", self.client.page_gaps)
                if came - due > COURSE_GAP_S]
        for take, start, end in watched:
            for due, came in gaps:
                if due < end and came > start:
                    what = f"the window stood still for {came - due:.2f} s"
                    self._window_late(take, due, came, what)
                    why[take] = f"{take}: {what}"
            if machine := self._machine.verdict(start, end):
                why[take] = f"{take}: {machine}"
        return why

    def _window_late(self, take: str, begin: float, end: float, what: str) -> None:
        """`begin`, `end`: time.monotonic(). Entered by the clock of the window's machine: whether that stood still
        then, or the window alone, is for who watched it to say (scripts/ui-lateness.py). On this machine the watch says
        so at once, and a window that was late while its machine ran has failed, whatever a later run brings."""
        since = time.time() - time.monotonic()
        self.ledger.window_late(take, self.client.page_clock(begin + since), self.client.page_clock(end + since), what,
                                judged=not self._window_elsewhere)
        if not self._window_elsewhere and not self._machine.excuses(begin, end):
            self.ledger.fail("window", f"{take}: {what}, and its machine ran", takes=(take,))

    # ── through the controls ─────────────────────────────────────────

    def _click(self, testid: str) -> None:
        try:
            self._ui_call(f"click on {testid}", lambda: self.client.click(testid=testid, instant=True))
        except TimeoutError:
            raise
        except Exception as error:  # the harness rejected it (not in the page)
            raise NotSet(str(error)) from error

    def _through_controls(self, layer: int, wants: list[Want]) -> None:
        """Selects first (they decide which controls exist), then the switches (a time gives way to a note value with
        SYNC on), then the rest; points and cells one by one."""
        wants = self._with_the_engine_that_shows_it(layer, self._before_it_is_hidden(layer, wants))
        # A list that a switch brings comes after it, and one that a list brings ("its test id=the text") or may hide after that one.
        lists = [want for want in wants if want.control.kind == "select"]
        hidden = {number for entries in (self.fixture.get("ui_hidden_by_engine") or {}).values() for entry in entries for number in entry["hides"]}
        by_a_list = [want for want in lists if "=" in want.control.spec.get("with", "") or want.number in hidden]
        selects = [want for want in lists if "with" not in want.control.spec and want not in by_a_list]
        brought = [want for want in lists if want not in selects and want not in by_a_list]
        linked = [want for want in wants if want.control.kind != "select" and want.control.spec.get("moves")]
        if selects:
            before = self._read_layer(layer)
            self._leave_other_engines(layer, selects, before)
            self._by_view(layer, selects)
            self._bring_back(layer, wants, before)
        self._by_view(layer, by_a_list)
        if linked:
            before = self._read_layer(layer)
            self._by_view(layer, linked)
            self._bring_back(layer, wants, before)
            wants = [want for want in wants if want not in linked]
        self._by_view(layer, [want for want in wants if want.control.kind in ("toggle", "choice")])
        self._by_view(layer, brought)
        self._by_view(layer, [want for want in wants if want.control.kind == "knob"])
        self._by_view(layer, [want for want in wants if want.control.kind in DRAGGED])

    def _before_it_is_hidden(self, layer: int, wants: list[Want]) -> list[Want]:
        """What an engine leaves out of the window (the warps for Phase Distortion, the unison for noise), or a type of the
        filter (the morph, for the ladder), keeps its value there. A player sets it first and chooses the engine after it,
        from one that shows it. What is left to set."""
        hidden = self.fixture.get("ui_hidden_by_engine") or {}
        for number, entry in ((number, entry) for number, entries in hidden.items() for entry in entries):
            if not any(want.number in entry["hides"] for want in wants):
                continue
            held = self._read_layer(layer)
            now = held.get(number, 0.0)
            chosen = next((want for want in wants if want.number == number), None)
            if round(now if chosen is None else float(chosen.value)) not in entry["engines"]:
                continue
            first = [want for want in wants if want.number in entry["hides"]]
            if round(now) in entry["engines"]:
                select = self.fixture["ui_selects"][number]
                if all(self._near(held, want, float(want.value), READ_BACK_REL * max(1.0, abs(float(want.value)))) for want in first):
                    # Nothing to set, and nothing proved either.
                    for want in first:
                        self._values[want.param_id] = held[want.number]
                        self.ledger.stood(self.name_of(want.param_id), f"left out by the choice of {select['testid']}")
                    wants = [want for want in wants if want not in first]
                    continue
                # The first type of the filter shows them all, the subtractive engine too, but for its noise: it comes with
                # the waveform it had last.
                waves = (self.fixture.get("ui_waveform_selects") or {}).get(number)
                now_shown, rejected = held, {}
                if (control := self._control_of(number, now)) is not None:
                    self._show_via(Want(layer * LAYER_STRIDE + number, number, now, control))
                for select in [select] if waves is None else [waves] if round(now) < len(waves["values"]) else [select, waves]:
                    was = round(now_shown.get(number, 0.0))
                    if rejected or was not in entry["engines"]:
                        break
                    rejected = self._batch([{"action": "select", "testid": select["testid"], "value": select["values"][0]}])
                    now_shown = self._read_until(layer, lambda holds, number=number, was=was: round(holds.get(number, 0.0)) != was)
                    chose = select
                if rejected or round(now_shown.get(number, 0.0)) in entry["engines"]:
                    self.ledger.fail(f"select {chose['testid']}", f"{chose['testid']} did not bring {chose['values'][0]} {rejected or ''}".rstrip())
                    continue
                # What this choice moved beside the engine: a failure unless it names it, and put back either way.
                moves = {number, *self._control_of(number, 0.0).spec.get("moves", ())}
                for other, value in now_shown.items():
                    if other not in moves and value != held.get(other):
                        name = self.name_of(layer * LAYER_STRIDE + other)
                        self.ledger.fail(name, f"{name}: moved from {held.get(other)} to {value:g} by {chose['testid']}", moved=name)
                wants = list(wants)
                if chosen is None:
                    wants.append(Want(layer * LAYER_STRIDE + number, number, now, self._control_of(number, now)))
                self._bring_back(layer, wants, held)
            self._through_controls(layer, first)
            wants = [want for want in wants if want not in first]
        return wants

    def _with_the_engine_that_shows_it(self, layer: int, wants: list[Want]) -> list[Want]:
        """What the window shows for one engine only (the operators, for FM) or one waveform (the colour, for noise) is set
        by a player who wants another in the end too: choose that one, set it, and choose the other again. What is left to set."""
        for number, select in ((number, self.fixture[lists][number]) for number in self.fixture.get("ui_hidden_by_engine") or {}
                               for lists in ("ui_selects", "ui_waveform_selects") if number in self.fixture.get(lists, {})):
            for text in dict.fromkeys(want.control.spec.get("with", "") for want in wants):
                testid, _, engine = text.partition("=")
                if testid != select["testid"] or engine not in select["values"]:
                    continue
                shows = select["values"].index(engine)
                held = self._read_layer(layer)
                last = next((want for want in wants if want.number == number), None)
                if last is None:
                    last = Want(layer * LAYER_STRIDE + number, number, held.get(number, 0.0), self._control_of(number, held.get(number, 0.0)))
                if round(float(last.value)) == shows:
                    continue
                first = [want for want in wants if want.control.spec.get("with") == text
                         and not self._near(held, want, float(want.value), READ_BACK_REL * max(1.0, abs(float(want.value))))]
                there = self._states(first) if first else {}
                if last in wants and (now := [want for want in first if there.get(want.control.testid) is not None]):
                    # In the page as it stands, and the choice asked for may take it away.
                    self._through_controls(layer, now)
                    wants = [want for want in wants if want not in now]
                first = [want for want in first if there.get(want.control.testid) is None]
                if not first:
                    continue
                self._through_controls(layer, [Want(last.param_id, number, float(shows), self._control_of(number, float(shows))), *first])
                self._through_controls(layer, [last])
                wants = [want for want in wants if want not in first and want is not last]
        return wants

    def _bring_back(self, layer: int, wants: list[Want], before: dict) -> None:
        """A choice may bring values of its own, those it names (`moves`; `_try` fails one that brings others). What
        was set before comes back, by its control."""
        own = {want.number for want in wants}
        for number, value in self._read_layer(layer).items():
            param_id = layer * LAYER_STRIDE + number
            if number in own or value == before.get(number) or param_id not in self._values:
                continue
            control = self._control_of(number, before[number])
            if control is None:
                self._direct(param_id, before[number])
                self.ledger.only_direct(self.name_of(param_id), "brought back after a choice that moved it, no control")
            else:
                wants.append(Want(param_id, number, before[number], control))

    def _by_view(self, layer: int, wants: list[Want]) -> None:
        """Those that stand in the page first, then what each panel and each tab shows."""
        views = dict.fromkeys((want.control.panel, want.control.via) for want in sorted(wants, key=lambda w: len(w.control.via)))
        for panel, via in views:
            here = [want for want in wants if (want.control.panel, want.control.via) == (panel, via)]
            self._open_panel(panel)
            try:
                self._show_via(here[0])
            except NotSet as error:
                for want in here:
                    self._failed(want, f"is behind {' > '.join(via)}: {error}")
                continue
            self._try(layer, here)

    def _show_via(self, want: Want, instant: bool = False) -> None:
        """Click what shows a control. A tab shows its side however often it is clicked; a button that opens a
        drawer closes it again, so it is clicked only where the control is not there."""
        via = want.control.via
        if instant and self._shown == via:
            return
        for step in via:
            if step.startswith(TABS):
                if instant:
                    fire_and_forget(self.client, "click", testid=step, instant=True)
                else:
                    self._click(step)
            elif not instant and self._states([want]).get(want.control.testid) is None:
                self._click(step)
        if via:
            self._shown = via

    def _open_panel(self, panel: str | None) -> None:
        if panel is not None:
            from . import panels
            panels.open(self, panel)

    def _compare_moved(self) -> None:
        """What was set while something sounded is compared before it is thrown away: the engine is to lose it, or the
        window to be left, and no `flush_ui` comes to it. Read only; nothing is turned away to prove its control."""
        if not self._ui_active():
            return
        self._look_at_moves(list(self._wants.values()), last=True)
        self._arrivals.forget()

    def _look_at_moves(self, wants: list[Want], last: bool = False) -> list[Want]:
        """Compare what was moved while something sounded, and what moved with it; those of `wants` whose control has failed."""
        moved = [want for want in wants if want.moved]
        lost = []
        for layer in dict.fromkeys(want.param_id // LAYER_STRIDE for want in moved):
            if layer != (self._ui_layer or 0):
                self._show(layer)
            lost += self._moved_lost(layer, [want for want in moved if want.param_id // LAYER_STRIDE == layer], last)
        accused = self._moved_beside()
        lost += [want for want in wants if want not in lost and (want.param_id, want.control.testid) in accused]
        if last:
            for want in moved:
                if want not in lost and (want.param_id, want.control.testid) not in self._proved:
                    self.ledger.unproved(self.name_of(want.param_id), f"{want.control.testid} was moved while something sounded only, never alone", want.takes)
        self._movers.clear()
        self._stood = {}
        return lost

    def _moved_beside(self) -> set[tuple[int, str]]:
        """A parameter that nothing set, and that is not where it stood before the moves: one of the controls moved it
        beside its own, and the recording was made with it. Which: (param_id, testid) of each that did not yet prove,
        alone, that it moves nothing else."""
        movers = list(self._movers.values())
        if not movers:
            return set()
        if not self._stood:
            for want in movers:
                if (want.param_id, want.control.testid) not in self._proved:
                    self.ledger.unproved(self.name_of(want.param_id), f"{want.control.testid} was moved while something sounded, and before "
                                         "the engine was read a command came that may set parameters itself", want.takes)
            return set()
        mine = {self._own_id(want.param_id // LAYER_STRIDE, number) for want in movers for number in (want.number, *_beside(want.control))}
        strays = {param_id: value for param_id, value in self._read_layers({param_id // LAYER_STRIDE for param_id in self._stood}).items()
                  if param_id not in mine and param_id in self._stood and value != self._stood[param_id]}
        if not strays:
            return set()
        suspects = [want for want in movers if (want.param_id, want.control.testid) not in self._proved] or movers
        used = " or ".join(want.control.testid for want in suspects)
        takes = tuple(dict.fromkeys(take for want in suspects for take in want.takes))
        for param_id, value in strays.items():
            name = self.name_of(param_id)
            self.ledger.fail(name if len(suspects) > 1 else self.name_of(suspects[0].param_id),
                             f"{name}: moved from {self._stood[param_id]} to {value:g} by {used} while something sounded", takes=takes, moved=name)
        return {(want.param_id, want.control.testid) for want in suspects}

    def _moved_lost(self, layer: int, wants: list[Want], last: bool = False) -> list[Want]:
        """Compare what was set while something sounded; what did not arrive has failed and is not tried again. A
        control that is not in the page is left to be tried, or, if this is the `last` look at it, has failed."""
        moved, lost = [want for want in wants if want.moved], []
        for here, states in self._views(moved):
            goals = [(want, *self._goal(want, state)) for want in here if (state := states.get(want.control.testid)) is not None]
            held = self._read_until(layer, lambda now, goals=goals: all(self._near(now, want, goal, near) for want, goal, near in goals))
            for want, goal, near in goals:
                if not self._near(held, want, goal, near):
                    self._failed(want, self._differs(goal, near, held.get(want.number)) + " after the move")
                    lost.append(want)
                else:
                    self._courses_kept_up(want, states[want.control.testid])
                    if last and (early := self._ends_early(want, float(want.value), goal, near)) is not None:
                        self._failed(want, early)
            if last:
                for want in here:
                    if states.get(want.control.testid) is None:
                        self._failed(want, "was moved and is not in the page any more: what came of it cannot be compared")
        return lost

    def _views(self, wants: list[Want]):
        """(those that stand side by side, what their controls show), panel by panel and tab by tab."""
        for panel, via in dict.fromkeys((want.control.panel, want.control.via) for want in sorted(wants, key=lambda w: len(w.control.via))):
            here = [want for want in wants if (want.control.panel, want.control.via) == (panel, via)]
            self._open_panel(panel)
            try:
                self._show_via(here[0])
            except NotSet:
                yield here, {}
                continue
            yield here, self._states(here)

    def _courses_kept_up(self, want: Want, state: dict) -> None:
        """A control that stands right at the end was not led there if the window stood still on the way: such a
        recording is no measurement."""
        name = self.name_of(want.param_id)
        for key in [key for key in self._courses if key[1] == want.param_id]:
            course = self._courses.pop(key)
            goals = {value: self._goal(replace(want, value=value), state) for _at, value in [*course.sent, *course.after]}
            came = [entry for entry in self._arrivals.of(want.param_id) if entry[0] >= course.sent[0][0]]
            self.ledger.course(name, len(course.sent), len(came))
            if not self._arrivals.alive:
                self.ledger.invalid(key[0], f"{name}: the connection that listens for its course was lost")
                continue
            near = lambda sent, holds: abs(goals[sent][0] - holds) <= goals[sent][1]  # noqa: E731
            early = next((why for value in dict.fromkeys(value for _at, value in course.sent)
                          if value != want.value and (why := self._ends_early(want, value, *goals[value]))), None)
            if early is not None:
                self._failed(want, f"{early}, on its way")
            late = behind(course.sent, came, course.before, near, course.after)
            if late is not None:
                what = (f"{name}: {late - course.sent[0][0]:.2f} s into its course the engine was "
                        f"more than {COURSE_GAP_S} s behind {want.control.testid}")
                self.ledger.invalid(key[0], what)
                # It lasted until the engine had the value; one that never came, until now.
                end = caught_up([*course.sent, *course.after], came, late, near)
                self._window_late(key[0], late, time.monotonic() if end is None else end, what)

    def _leave_other_engines(self, layer: int, selects: list[Want], held: dict) -> None:
        """The waveforms are shown for the subtractive engine only: choose it first, as a player has to."""
        engines = self.fixture.get("ui_selects", {})
        waves = self.fixture.get("ui_waveform_selects", {})
        there = [want for want in selects if want.number in waves and want.control.testid == waves[want.number]["testid"]]
        batch = [{"action": "select", "testid": engines[want.number]["testid"], "value": engines[want.number]["values"][0]}
                 for want in there if held.get(want.number, 0.0) >= len(want.control.values)]
        if batch:
            for command, error in self._batch(batch).items():
                self.ledger.fail(f"select {command}", f"{command}: {error}")

    def _batch(self, commands: list[dict]) -> dict[str, str]:
        """Run commands in the UI at once; testid → why, for those it rejected."""
        result = self._ui_call(
            f"{len(commands)} UI commands",
            lambda: self.client.run_batch(commands, timeout=UI_SYNC_ATTEMPT_TIMEOUT_S),
        )
        return {error.get("testid"): str(error.get("error")) for error in result.get("errors", [])}

    def _states(self, wants: list[Want]) -> dict:
        testids = list(dict.fromkeys(want.control.testid for want in wants))
        return self._ui_call("the state of the controls", lambda: self.client.control_state(testids, reach=True))

    @staticmethod
    def _near(held: dict, want: Want, goal: float, near: float) -> bool:
        return abs(held.get(want.number, math.nan) - goal) <= near

    @staticmethod
    def _differs(goal: float, near: float, held: float | None) -> str:
        return (f"asked for {goal:g}, the engine holds {'nothing' if held is None else format(held, 'g')}"
                + (f" (allowed {near:.3g} off)" if near > READ_BACK_REL * max(1.0, abs(goal)) else ""))

    def _try(self, layer: int, wants: list[Want]) -> None:
        """What is proved goes at once. Each control that is not goes alone: of two that are exchanged and asked
        for the same value, each brings what the other was to bring, and what one moves of another's is put right
        by the other before anyone reads it."""
        runs = [(proved, list(run)) for proved, run in itertools.groupby(
            wants, key=lambda want: (want.param_id, want.control.testid) in self._proved)]
        for proved, run in runs:
            for together in [run] if proved else [[want] for want in run]:
                self._try_together(layer, together)

    def _try_together(self, layer: int, wants: list[Want]) -> None:
        """Set these values by their controls and compare what the engine holds then.

        Where the engine holds the value already, the control would prove
        nothing: it is turned to another value first, and has to bring that too.
        Once in a run is enough for that: a control that brought two values is
        wired, and where the engine holds the third already it is read back only.
        Proved is a control for its parameter: one test id may serve two of them,
        each behind a tab of its own (the cutoff of the two filters).
        """
        states = self._states(wants)
        before = self._read_layer(layer)
        # A layer is read with what all share; what its control does to layer A stands only there.
        beside_a = self._read_layer(0) if layer and any((want.param_id, want.control.testid) not in self._proved for want in wants) else None
        shown: list[tuple[Want, float, float]] = []  # with what the engine should hold, and how near
        for want in wants:
            state = states.get(want.control.testid)
            beside = want.control.spec.get("with")
            if state is None or state.get("disabled"):
                stands = self._near(before, want, float(want.value), READ_BACK_REL * max(1.0, abs(float(want.value))))
                if stands and (state is not None or beside):
                    # An amount whose kind is off: nothing to set, and nothing proved either.
                    self._values[want.param_id] = before[want.number]
                    self.ledger.stood(self.name_of(want.param_id), f"shown with {beside}" if state is None else "its control is disabled")
                elif state is not None:
                    self._failed(want, "is disabled")
                else:
                    self._failed(want, "is not in the page" + (f": it is shown with {beside}" if beside else ""))
            else:
                shown.append((want, *self._goal(want, state)))
        away = []
        for want, goal, near in list(shown):
            if self._near(before, want, goal, near) and (want.param_id, want.control.testid) in self._proved:
                self._holds(want, before[want.number], goal, near)
                shown.remove((want, goal, near))
            elif self._near(before, want, goal, near):
                other = self._another(want, goal, near, states[want.control.testid])
                if other is None:
                    self._failed(want, "has no other value to prove it by")
                else:
                    # As near as that value can be set: the one asked for may be exact, by a key.
                    away.append((want, other, self._goal(replace(want, value=other), states[want.control.testid])[1]))
        turned_back = self._operate(layer, away, before) if away else before
        useless = [want for want, other, near in away if not self._near(turned_back, want, other, near)]
        shown = [entry for entry in shown if entry[0] not in useless]
        if not shown:
            return
        after = self._operate(layer, shown, turned_back)
        mine = {want.number for want in wants}
        # What a control moves beside its own parameter as a player expects it to, it says itself.
        mine |= {number for want, _goal, _near in shown for number in _beside(want.control)}
        # Also what moved only on the way to the other value: a second parameter that is turned to the same value and
        # stood there already is back where it was.
        others = {number: value for held in (turned_back, after) for number, value in held.items() if number not in mine and value != before.get(number)}
        in_a = {} if beside_a is None else {
            number: value for number, value in self._read_layer(0).items()
            if value != beside_a.get(number) and number not in others and not (number in mine and self._is_shared(layer, number))}
        for want, goal, near in shown:
            if self._near(after, want, goal, near):
                self._holds(want, after[want.number], goal, near)
                if not others and not in_a:
                    self._proved.add((want.param_id, want.control.testid))
        if (others or in_a) and all(self._near(after, *entry) for entry in shown):
            # Each did what it was asked to, and one of them something else as well.
            used = ", ".join(want.control.testid for want, _goal, _near in shown)
            for name, was, now in [*((self.name_of(layer * LAYER_STRIDE + number), before.get(number), value) for number, value in others.items()),
                                   *((self.name_of(number) + " of layer A", beside_a.get(number), value) for number, value in in_a.items())]:
                # It stands against the parameter that was moved until that is set again, and against the one whose
                # control did it: that is wired wrongly, whatever is put right after it.
                self.ledger.fail(name if len(shown) > 1 else self.name_of(shown[0][0].param_id),
                                 f"{name}: moved from {was} to {now:g} by {used}", moved=name)

    def _is_shared(self, layer: int, number: int) -> bool:
        """One value for all layers (the volume): set from any of them it moves in layer A, where it is kept."""
        return layer * LAYER_STRIDE + number not in self._defaults()

    def _holds(self, want: Want, held: float, goal: float, near: float) -> None:
        """The engine holds what the control of `want` stands for: `goal`, which is the value asked for or where the control ends."""
        self._values[want.param_id] = held
        self.ledger.through_ui(self.name_of(want.param_id))
        if abs(held - float(want.value)) > READ_BACK_REL * max(1.0, abs(held)):
            self.ledger.rounded(self.name_of(want.param_id), f"{want.value:g} asked for, {held:g} held")
        if (early := self._ends_early(want, float(want.value), goal, near)) is not None:
            self._failed(want, early)

    def _operate(self, layer: int, targets: list[tuple[Want, float, float]], before: dict) -> dict:
        """Bring the controls to these values and read the engine until it holds them. Enters what it does not."""
        rejected = self._ui_follows(targets, before)
        told = [(want.control.testid, self._commands(want, value, before.get(want.number))) for want, value, _near in targets]
        batch = [command | {"instant": True} for testid, commands in told if testid not in rejected for command in commands]
        if batch:
            # A button of a row is clicked under its own name, the row stands for the parameter.
            row = {command["testid"]: testid for testid, commands in told for command in commands}
            rejected |= {row.get(testid, testid): why for testid, why in self._batch(batch).items()}
        for want, value, _near in targets:
            if want.control.kind in DRAGGED and want.control.testid not in rejected:
                try:
                    self._drag(want, value, before.get(want.number))
                except NotSet as error:
                    rejected[want.control.testid] = str(error)
        after = self._read_until(layer, lambda held: all(
            want.control.testid in rejected or self._near(held, want, value, near) for want, value, near in targets))
        mine = {want.number for want, _value, _near in targets}
        strange = [number for number, value in after.items() if number not in mine and value != before.get(number)]
        for want, value, near in targets:
            if want.control.testid in rejected:
                self._failed(want, f"rejected it: {rejected[want.control.testid]}")
            elif not self._near(after, want, value, near):
                self._failed(want, self._differs(value, near, after.get(want.number))
                             + (f"; it moved {', '.join(self.name_of(number) for number in strange[:3])}" if strange else ""))
        return after

    def _ui_follows(self, targets: list[tuple[Want, float, float]], held: dict) -> dict[str, str]:
        """A switch is turned over and a point dragged from where the UI shows it: wait until that is what the
        engine holds. testid → why, for those that never showed it."""
        waiting = [(want, near) for want, _value, near in targets if want.control.kind in ("toggle", "point")]
        deadline = time.monotonic() + UI_FOLLOWS_S
        while waiting:
            states = self._states([want for want, _near in waiting])
            waiting = [(want, near) for want, near in waiting
                       if not self._shows(want, held.get(want.number), near, states.get(want.control.testid))]
            if time.monotonic() >= deadline:
                break
            if waiting:
                time.sleep(0.03)
        return {want.control.testid: f"it does not show the {held.get(want.number)} the engine holds" for want, _near in waiting}

    def _failed(self, want: Want, why: str) -> None:
        self.ledger.fail(self.name_of(want.param_id), f"{self.name_of(want.param_id)}: {want.control.testid} {why}", takes=want.takes)

    def _goal(self, want: Want, state: dict) -> tuple[float, float]:
        """What the engine should hold after the control, and how far off its steps may leave it."""
        value = float(want.value)
        rounding = READ_BACK_REL * max(1.0, abs(value))
        kind, spec = want.control.kind, want.control.spec
        if kind in ("select", "toggle", "choice"):
            return value, rounding
        if self._is_home(want, value):
            return float(spec["home"]), rounding  # by the key, exactly
        if kind == "step":
            # Pressed at a height of the cell: a pixel is its step.
            return min(1.0, max(0.0, value)), 1.0 / max(1.0, float(state.get("height") or 1.0)) + rounding
        if kind == "point":
            rest = float(spec.get("rest", 0.0))
            low, high = spec.get("range", (-math.inf, math.inf))
            goal = min(float(high), max(float(low), value))
            if abs(goal - value) > rounding:
                self.ledger.beyond(self.name_of(want.param_id), f"{value:g}, the control ends at {goal:g}")
            if abs(goal - rest) < float(spec.get("snap", 0.0)):
                goal = rest
            if self._is_home(want, goal):
                return float(spec["home"]), rounding
            unit = abs(float(state.get("unit") or 0.0))  # pixels; one that does not say has no tolerance, and is not dragged
            return goal, (1.0 / unit if unit else 0.0) + rounding
        low, high = state.get("min"), state.get("max")
        goal = max(value, float(low)) if low is not None else value
        goal = min(goal, float(high)) if high is not None else goal
        near = 0.5 * self._step(want, state) + rounding
        if abs(goal - value) > near:
            self.ledger.beyond(self.name_of(want.param_id), f"{value:g}, the control ends at {goal:g}")
        return goal, near

    def _ends_early(self, want: Want, value: float, goal: float, near: float) -> str | None:
        """Why a control that stops at `goal` is one of its own making: the engine takes the value, and the fixture
        has no reason for the window to end there. A value the engine does not take either is only named (`beyond`)."""
        least, most = self._ranges().get(want.number, (math.inf, -math.inf))
        if abs(goal - value) <= near or not least <= value <= most or want.number in (self.fixture.get("ui_ends_before_the_engine") or {}):
            return None
        return f"ends at {goal:g}, {value:g} asked for; the engine takes {least:g} to {most:g}"

    @staticmethod
    def _step(want: Want, state: dict) -> float:
        """The step of a control, as it says itself; else as the fixture says."""
        step = state.get("step")
        return float(want.control.spec.get("step", 0.0) if step is None else step)

    @staticmethod
    def _is_on(want: Want, value: float) -> bool:
        """Whether a switch is on at this value: the power button of the filter is on where its bypass is 0."""
        on, off = (float(want.control.spec.get(key, default)) for key, default in (("on", 1.0), ("off", 0.0)))
        return abs(value - on) < abs(value - off)

    @staticmethod
    def _shows(want: Want, value: float | None, near: float, state: dict | None) -> bool:
        if state is None or value is None:
            return False
        if want.control.kind == "toggle":
            return state.get("on") == TransportAdapter._is_on(want, value)
        now = state.get("value")
        return now is None or abs(float(now) - value) <= near

    @staticmethod
    def _another(want: Want, goal: float, near: float, state: dict) -> float | None:
        """A value the control can show that is clearly not the goal."""
        if want.control.kind == "toggle":
            return float(want.control.spec.get("off", 0.0) if TransportAdapter._is_on(want, goal) else want.control.spec.get("on", 1.0))
        if want.control.kind == "order":
            return float(int(goal) ^ 1)  # the last two exchanged
        choices = want.control.spec.get("choices")
        if choices:
            there = [float(value) for value in choices if abs(float(value) - goal) > near]
            return min(there, key=lambda value: (abs(value - goal), value)) if there else None
        if want.control.kind == "select":
            there = [index for index, text in enumerate(want.control.values) if text and index != int(goal)]
            return float(min(there, key=lambda index: (abs(index - goal), index))) if there else None
        if want.control.kind == "point":
            low, high = (float(end) for end in want.control.spec.get("range", (-1.0, 1.0)))
        elif want.control.kind == "step":
            low, high = 0.0, 1.0
        else:
            low, high = (default if state.get(end) is None else float(state[end]) for end, default in (("min", 0.0), ("max", 1.0)))
        # A tenth of the way, or more where the control is coarser than that.
        step = TransportAdapter._step(want, state)
        way = max(0.1 * (high - low), step, 4.0 * near)
        if goal + way <= high:
            return goal + way
        if goal - way >= low:
            return goal - way
        # A knob of two or three stops has no room for that. Its end further off is another stop, and that is enough.
        end = high if high - goal >= goal - low else low
        return end if step > 0.0 and abs(end - goal) > near else None

    @staticmethod
    def _commands(want: Want, value: float, stands: float | None) -> list[dict]:
        """What the window is told to bring this control to `value`, from where it stands."""
        control = want.control
        less = control.spec.get("less")
        if control.kind == "choice" and less is not None and stands is not None:
            # A row that only adds (the key frames of the wavetable): beside it a button takes one away. A count that no
            # button of the row brings is reached from the next one up.
            commands = []
            if value > stands:
                stands = min(count for count in map(float, control.spec["choices"]) if count >= value)
                commands.append({"action": "click", "testid": _choice(control.spec["choices"], stands)})
            return commands + [{"action": "click", "testid": less}] * round(stands - value)
        command = TransportAdapter._command(want, value)
        return [] if command is None else [command]

    @staticmethod
    def _command(want: Want, value: float) -> dict | None:
        control = want.control
        choices = control.spec.get("choices", {})
        if control.kind == "choice":
            button = _choice(choices, value)
            return None if button is None else {"action": "click", "testid": button}
        if control.kind == "select" and choices:
            return {"action": "select", "testid": control.testid, "value": _choice(choices, value) or f"{value:g}"}
        if control.kind == "select":
            index = int(value)
            text = control.values[index] if index < len(control.values) else str(index)
            return {"action": "select", "testid": control.testid, "value": text}
        if control.kind == "knob":
            return {"action": "set_knob", "testid": control.testid, "value": value}
        if control.kind == "toggle":
            return {"action": "click", "testid": control.testid}
        return None  # dragged or pressed one after the other: the UI follows one pointer at a time

    @staticmethod
    def _is_home(want: Want, goal: float) -> bool:
        """Whether the Home key puts this point where it is to go."""
        home = want.control.spec.get("home")
        return want.control.kind in ("point", "step") and home is not None and abs(goal - float(home)) <= READ_BACK_REL

    def _drag(self, want: Want, goal: float, stands: float | None) -> None:
        """A point is dragged from where it stands, as far as its drawing says a unit is, and put at the value of its
        Home key with that key; a cell of the step LFO and a bar of the wavetable are pressed at the height of their value."""
        if self._is_home(want, goal):
            testid = want.control.testid
            try:
                self._ui_call(f"Home on {testid}", lambda: self.client.key("Home", testid=testid))
            except TimeoutError:
                raise
            except Exception as error:  # the harness rejected it (not in the page)
                raise NotSet(str(error)) from error
            return
        if want.control.kind == "order":
            fx_order.work(self, want.control.spec["chips"], goal, UI_FOLLOWS_S)
            return
        if want.control.kind == "step":
            y = min(0.999, max(0.001, 1.0 - goal))
            points, pixels = [[0.5, y], [0.5, y]], False
            if stands is not None and stands < 0.0:
                # A bar keeps the way its partial swings; off and let go, it forgets it.
                self._pressed(want, [[0.5, 0.999], [0.5, 0.999]])
        else:
            start = float(want.control.spec.get("rest", 0.0) if stands is None else stands)
            # In pixels: a point that was touched is drawn larger, and one that is left shrinks while it is asked for its height.
            state = self._states([want]).get(want.control.testid) or {}
            if not state.get("unit"):
                raise NotSet("does not say how far it is dragged for a unit")
            travel = (goal - start) * float(state["unit"])
            points, pixels = [[0.0, 0.0], [0.0, 0.5 * travel], [0.0, travel]], True
        self._pressed(want, points, pixels)

    def _pressed(self, want: Want, points: list[list[float]], pixels: bool = False) -> None:
        try:
            self._ui_call(f"drag of {want.control.testid}", lambda: self.client.draw(points, testid=want.control.testid, pixels=pixels))
        except TimeoutError:
            raise
        except Exception as error:  # the harness rejected it (not in the page)
            raise NotSet(str(error)) from error

    def _take_up(self, want: Want) -> tuple[float | None, Course | None]:
        """Show the control of `want` and note that it is moved: what it holds, and in a recording its course there."""
        layer, in_take = want.param_id // LAYER_STRIDE, self._in_take()
        if layer != (self._ui_layer or 0):
            if in_take:
                fire_and_forget(self.client, "click", testid=f"radio-layer-{'abcd'[layer]}", instant=True)
                self._ui_layer = layer
            else:
                self._show(layer)
        if not in_take:
            self._open_panel(want.control.panel)
        try:
            self._show_via(want, instant=in_take)
        except NotSet:
            pass  # found when it is read back
        if not (in_take or self._movers):
            self._stood = self._read_layers(range(LAYER_COUNT))
        self._movers[want.param_id] = want
        known = self._values.get(want.param_id)
        current = self._courses.setdefault((self._take_id or "", want.param_id), Course(known)) if in_take else None
        return known, current

    def ride(self, name_or_id, points: list[tuple[float, float]], groups=()) -> list[float] | None:
        """In a take, a control led through `points` of (seconds from now, value) by the clock of the page, and the notes
        of `groups` (as play_plan takes them) from the same moment. Returns how late each value went, in seconds.
        None, and nothing is sent, where there is no window or the control is no knob: then it is led from here."""
        param_id = self._number_of(name_or_id)
        number = param_id % LAYER_STRIDE
        with self._lock:
            control = self._control_of(number, points[0][1]) if self._ui_active() and self._in_take() and number not in matrix.NUMBERS else None
            if control is None or control.kind != "knob":
                return None
            earlier = self._wants.pop(param_id, None)
            self._past_the_window.discard(param_id)
            want = Want(param_id, number, points[-1][1], control, moved=True,
                        takes=tuple(dict.fromkeys([*(earlier.takes if earlier else ()), self._take_id])))
            _known, course = self._take_up(want)
            self._wants[param_id] = want
            events, asked = self._planned(groups), time.monotonic()
            try:
                went = self.client.ride(control.testid, [(1000.0 * at, value) for at, value in points], events)
            except TimeoutError:
                raise
            except Exception as error:  # the harness rejected it
                self._failed(want, f"rejected it: {error}")
                return []
            # From when it was asked for: the page began by as much later as the message was on its way, and what came of
            # a value must not lie before it.
            sent = [(asked + ms / 1000.0, float(value)) for ms, (_at, value) in zip(went, points)]
            course.sent.extend(sent)
            for (_take, other), earlier_course in self._courses.items():
                if other == param_id and earlier_course is not course:
                    earlier_course.after.extend(sent)
            self._values[param_id] = float(points[-1][1])
            behind_s = time.time() - time.monotonic()
            self._event_log.extend((behind_s + at, "set_param", param_id, value) for at, value in sent)
            return [ms / 1000.0 - at for ms, (at, _value) in zip(went, points)]

    def _move(self, want: Want) -> None:
        """Set a value by its control while something sounds: without the way of the cursor, which takes half a
        second, and without turning the control away first. In a recording nothing is waited for either, a move in
        40 steps has 50 ms for each; under a held note the engine has the value when this returns. `flush_ui`
        compares and proves the control when it is quiet."""
        value, kind = float(want.value), want.control.kind
        layer, in_take = want.param_id // LAYER_STRIDE, self._in_take()
        known, current = self._take_up(want)
        now = time.monotonic()
        if current is not None:
            current.sent.append((now, value))
        for (_take, param_id), course in self._courses.items():
            if param_id == want.param_id and course is not current:
                course.after.append((now, value))
        if known is None and not in_take:
            known = self._read_layer(layer).get(want.number)
        if kind in DRAGGED:
            try:
                self._drag(want, value, known)
            except NotSet:
                pass  # found when it is read back
        elif kind == "toggle" and known is not None and self._is_on(want, known) == self._is_on(want, value):
            pass  # a click would turn it over
        else:
            commands = [{**command, "instant": True} for command in self._commands(want, value, known)]
            if in_take:
                for command in commands:
                    fire_and_forget(self.client, command.pop("action"), **command)
            elif commands:
                self._batch(commands)
        want.moved = True
        self._values[want.param_id] = value
        if not in_take:
            state = self._states([want]).get(want.control.testid)
            if state is not None:
                goal, near = self._goal(want, state)
                self._values[want.param_id] = self._read_until(
                    layer, lambda held: self._near(held, want, goal, near)).get(want.number, value)

    def _read_until(self, layer: int, done) -> dict:
        """What the engine holds, read until `done` says so or READ_BACK_S are over. Only the time the engine answers
        in counts: an engine that stood still for seconds has not yet heard what the control sent."""
        left = READ_BACK_S
        while True:
            asked = time.monotonic()
            held = self._read_layer(layer)
            if done(held) or left <= 0.0:
                return held
            time.sleep(READ_AGAIN_S)
            left -= min(time.monotonic() - asked, 5 * READ_AGAIN_S)

    def engine_holds(self, name_or_id, value: float, near: float) -> bool:
        """Whether the engine holds a value just set (to `near`), waited for where a control sends it: what goes
        straight to the engine next would overtake it. Without the UI both go one way, one after the other."""
        if not self._ui_active():
            return True
        layer, number = divmod(self._number_of(name_or_id), LAYER_STRIDE)

        def there(held: dict) -> bool:
            return number in held and abs(held[number] - float(value)) <= near
        with self._lock:
            return there(self._read_until(layer, there))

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

    def _control_of(self, number: int, value) -> Control | None:
        """The control for a parameter and a value, and the tabs it is behind."""
        control = self._named_control(number, value)
        entry = self.fixture.get("ui_window", {}).get(number)
        if control is not None and entry is not None and entry["testid"] == control.testid:
            control.via = control.via or tuple(entry.get("via", ()))
            control.spec = {key: entry[key] for key in ("with", "moves", "leads") if key in entry} | control.spec
        return control

    def _named_control(self, number: int, value) -> Control | None:
        waves = self.fixture.get("ui_waveform_selects", {}).get(number)
        if waves is not None and isinstance(value, (int, float)) and 0 <= float(value) < len(waves.get("values", [])):
            return Control("select", waves["testid"], values=waves["values"])
        select = self.fixture.get("ui_selects", {}).get(number)
        if select is not None:
            return Control("select", select["testid"], values=select.get("values", []))
        cell = self.fixture.get("ui_step_cells", {}).get(number)
        if cell is not None:
            return Control("step", cell)
        bar = self._bar(number)
        if bar is not None:
            return bar if float(value) >= 0.0 else None  # it sets how loud a partial is, not which way round it swings
        point = self.fixture.get("ui_points", {}).get(number)
        if point is not None:
            field = self.fixture.get("ui_window", {}).get(number)
            if field is not None and field["kind"] == "knob" and self._live():
                # A drag takes half a second, a ride has a step every 25 ms: while something sounds the number beside
                # the curve is turned, and the point is tried in the quiet.
                return Control("knob", field["testid"])
            return Control("point", point["testid"], spec=point)
        order = self.fixture.get("ui_order", {}).get(number)
        if order is not None and fx_order.is_order(float(value)):
            return Control("order", order["testid"], spec=order)
        # Switches, and what is in a panel that has to be opened (core/panels.py).
        entry = self.fixture.get("ui_panel", {}).get(number)
        if entry is not None:
            return Control(entry["kind"], entry["testid"], spec=entry, panel=entry.get("panel"))
        self.build_param_map()
        knob = self._param_map.get(number)
        if knob:
            return Control("knob", knob)
        # Everything else the window has a control for (data/ui_controls.json, made by the walk of the window).
        entry = self.fixture.get("ui_window", {}).get(number)
        if entry is None or entry["kind"] in ("surface", "route"):
            return None
        testid = entry["testid"]
        if entry["kind"] == "choice":
            testid = _choice(entry["choices"], float(value))
            if testid is None and "less" in entry and value == round(value) and 1 <= value < min(map(float, entry["choices"])):
                testid = entry["testid"]  # by the button beside the row
            if testid is None:
                return None
        return Control(entry["kind"], testid, spec=entry, via=tuple(entry.get("via", ())))

    def _bar(self, number: int) -> Control | None:
        """The bar of a partial of the user's wavetable: the editor shows one key frame at a time, by its button."""
        bars = self.fixture.get("ui_bars")
        if not bars or not 0 <= number - bars["first"] < bars["keys"] * bars["of_a_key"]:
            return None
        key, partial = divmod(number - bars["first"], bars["of_a_key"])
        return Control("step", bars["testid"].format(partial), via=(bars["key"].format(key + 1),),
                       spec={"home": self._defaults()[number], "with": bars["with"], "moves": bars["moves"]})

    def set_param(self, name_or_id, value) -> None:
        """Set a synth parameter: on the UI path by its control, else straight to the engine.

        The value waits until the UI catches up (`flush_ui`, before the next
        note, recording or command); while something sounds or is recorded it
        goes by its control at once (`_move`). A parameter without a control
        goes straight to the engine, and is named at the end of the run.
        """
        param_id = self._number_of(name_or_id)
        with self._lock:
            if not self._ui_active():
                if self.ui_asked and self.client:
                    self.ledger.only_direct(self.name_of(param_id), "the suite sets it without the UI")
                self._direct(param_id, value)
                self._values[param_id] = float(value)
                time.sleep(AFTER_A_VALUE_S)
            elif param_id % LAYER_STRIDE in matrix.NUMBERS:
                slot, field_of = divmod(param_id % LAYER_STRIDE - matrix.BASE, matrix.STRIDE)
                if self._live():
                    # It takes two or three clicks: no move in time with a recording.
                    self.ledger.fail(self.name_of(param_id), f"{self.name_of(param_id)}: a route of the matrix is not set "
                                     "by hand while something sounds", takes=(self._take_id,) if self._in_take() else ())
                    self._direct(param_id, value)
                    self._values[param_id] = float(value)
                else:
                    self._routes.setdefault((param_id // LAYER_STRIDE, slot), {})[field_of] = float(value)
            else:
                control = self._control_of(param_id % LAYER_STRIDE, value)
                if (waiting := self._wants.get(param_id)) is not None and waiting.moved and not self._live():
                    self.flush_ui()  # its course in the recording is judged before another value takes its place
                earlier = self._wants.pop(param_id, None)
                if control is None:
                    entry = self.fixture.get("ui_window", {}).get(param_id % LAYER_STRIDE)
                    without = self.fixture.get("ui_without_control", {}).get(param_id % LAYER_STRIDE)
                    if entry is None and without is not None:
                        self.ledger.only_direct(self.name_of(param_id), without)
                    elif param_id in self.fixture.get("ui_order", {}):
                        self.ledger.only_direct(self.name_of(param_id), f"{value:g} is the number of no order: no hand can set it")
                    elif self._bar(param_id % LAYER_STRIDE) is not None:
                        self.ledger.only_direct(self.name_of(param_id), "below 0 the partial swings the other way round, "
                                                "which comes from a wave that is drawn or dropped and not from its bar")
                    elif entry is None:
                        # A control that names another parameter leaves its own without one.
                        self.ledger.fail(self.name_of(param_id), f"{self.name_of(param_id)}: no control of the window says it sets "
                                         "it, and it is not among those known to have none (ui_without_control)")
                    elif not self._live() and abs(self._read_layer(param_id // LAYER_STRIDE).get(param_id % LAYER_STRIDE, math.nan)
                                                  - float(value)) <= READ_BACK_REL * max(1.0, abs(float(value))):
                        # A drawing that stands there already: nothing to set, and nothing proved either.
                        self.ledger.stood(self.name_of(param_id), f"{entry['testid']} is drawn by hand, and it stands at that value")
                    else:
                        # It could be set by hand: sent past its control it would count for nothing and pass.
                        self.ledger.fail(self.name_of(param_id), f"{self.name_of(param_id)}: {entry['testid']} sets it in the "
                                         f"window, but not to {value:g} in a way the suites know")
                    self._direct(param_id, value)
                    self._values[param_id] = float(value)
                    self._past_the_window.add(param_id)
                    time.sleep(AFTER_A_VALUE_S)
                else:
                    self._past_the_window.discard(param_id)
                    want = Want(param_id, param_id % LAYER_STRIDE, value, control,
                                takes=tuple(dict.fromkeys([*(earlier.takes if earlier else ()), *([self._take_id] if self._in_take() else [])])))
                    if self._live():
                        began = time.monotonic()
                        self._move(want)
                        if self._in_take():
                            time.sleep(max(0.0, began + AFTER_A_VALUE_S - time.monotonic()))
                    self._wants[param_id] = want
        self._event_log.append((time.time(), "set_param", param_id, value))

    def _number_of(self, name_or_id) -> int:
        if not isinstance(name_or_id, str):
            return int(name_or_id)
        param_id = self.fixture.get(name_or_id)
        if param_id is None:
            raise KeyError(f"Unknown param '{name_or_id}' — not in fixture")
        return param_id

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
        if velocity is None:
            self._held.discard(int(note))
        else:
            self._held.add(int(note))
        if self.client and not self.internal_mode:
            if velocity is None:
                fire_and_forget(self.client, action, note=int(note))
            else:
                fire_and_forget(self.client, action, note=int(note), velocity=velocity)
        elif velocity is None:
            self._send(json.dumps({"cmd": action, "id": int(note)}))
        else:
            self._send(json.dumps({"cmd": action, "id": int(note), "val": velocity}))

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
            self._held |= set(notes)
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
            self._held -= set(notes)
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
        events = self._planned(groups)
        if self.client and not self.internal_mode:
            fire_and_forget(self.client, "notes_plan", events=events)
        else:
            self.ws_send(json.dumps({"cmd": "notes_plan", "events": events}))
        return True

    def _planned(self, groups) -> list[dict]:
        """The notes of a plan as the engine takes them, noted as played from now on."""
        # They sound from now to the last event: a control moved meanwhile is heard.
        self._plan_until = time.monotonic() + max((t_s for _kind, t_s, *_ in groups), default=0.0)
        for kind, t_s, velocity, notes in groups:
            for note in notes:
                self._event_log.append((time.time() + t_s, f"plan_{kind}", int(note), velocity))
        return [{"ms": round(t_s * 1000.0, 3), "on": kind == "on", "notes": [int(n) for n in notes], "val": velocity}
                for kind, t_s, velocity, notes in groups]

    def fx_bypass(self) -> None:
        """Bypass all FX (from fixture config)."""
        for pid in self.fixture.get("fx_bypass_params", []):
            self.set_param(pid, 0.0)
        time.sleep(0.02)

    def reset(self) -> None:
        """Reset synth state: on the UI path by its INIT button alone, which
        asks the engine for the same as the `reset` command of the other path."""
        if self._ui_active():
            self.init_preset()
            if self._ui_layer not in (None, 0):
                self._show(0)
        else:
            self._forget()
            self._send(json.dumps({"cmd": "reset"}))
        self._event_log.append((time.time(), "reset", 0, 0))
        time.sleep(0.3)

    def init_preset(self) -> None:
        """Click INIT button — resets ALL params to clean default. Full FX isolation.

        What waits for its control is dropped: INIT would take it back before
        anything sounds. The engine has to hold the defaults of its table then,
        in all layers; what it does not is entered as failed.
        """
        if self.client:
            with self._lock:
                self._forget()
                # Until the engine holds the preset and the window shows it: fired
                # blindly, the preset can arrive after the parameters that follow
                # and wipe them, and the window shuts the tab that was opened next.
                self._ui_call("INIT", self.client.init)
                if self._ui_active():
                    state = {layer * LAYER_STRIDE + number: value for layer in range(4) for number, value in self._read_layer(layer).items()}
                    defaults = self._defaults()
                    # A number the table has not: this engine was not built from this tree.
                    # What the layers share is read with each of them, and stands in the table once.
                    asked = {number: defaults.get(number, defaults.get(number % LAYER_STRIDE, math.nan)) for number in state}
                    left = [number for number, value in state.items()
                            if not abs(value - asked[number]) <= READ_BACK_REL * max(1.0, abs(value))]
                    if left:
                        self.ledger.fail("INIT", f"INIT: btn-header-init left {', '.join(f'{self.name_of(number)} at {state[number]:g}, not {asked[number]:g}' for number in left[:3])}"
                                                 f"{f' and {len(left) - 3} more' if len(left) > 3 else ''}")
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
            self.set_param(param_id, value)
        time.sleep(0.05)

    def sine_ref(self) -> None:
        """Set up sine reference signal (from fixture config)."""
        for param_id, value in self.fixture.get("sine_ref_setup", []):
            self.set_param(param_id, value)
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


# A suite with a recording that is no measurement runs again, this often at most; so does the calibration before it.
REPEATS = 3
# What a test needs (path_scoring.py, UI_PASS_SCORE).
PASS_SCORE = 9.0


def is_red(result) -> bool:
    """Whether a test failed, on any path. The suites that score a path themselves give a score and no verdict.
    Not checked inside is no fail there; the pass through the UI is read all the same."""
    if not isinstance(result, dict) or result.get("informational"):
        return False
    inside = () if result.get("not_checked") else (("passed", "objective_score"),)
    return any(not result[verdict] if result.get(verdict) is not None
               else result.get(score) is not None and float(result[score]) < PASS_SCORE
               for verdict, score in (*inside, ("ui_passed", "ui_score")))


def _by_name(results) -> dict:
    """The tests of a run by their name, the second of a name apart from the first. A suite returns a list of them,
    or {"tests": {name: test}}."""
    if isinstance(results, dict):
        return {(name, 0): test for name, test in results.get("tests", {}).items()}
    tests, seen = {}, {}
    for test in results or []:
        name = str(test.get("name")) if isinstance(test, dict) else ""
        seen[name] = seen.get(name, -1) + 1
        tests[name, seen[name]] = test
    return tests


def _with_tests(results, tests: dict):
    if not tests:
        return results
    if isinstance(results, dict):
        return {**results, "tests": {name: test for (name, _nth), test in tests.items()}}
    return list(tests.values())


def _record_the_loop(adapter) -> None:
    """The UR22 recorder runs before a pass begins. Where it cannot be started again nothing that follows is judged
    over the loop: the process ends as not measured, at once."""
    from .ur22 import ur22_capture_resume
    try:
        ur22_capture_resume(direct=not getattr(adapter, "window_only", False))
    except (RuntimeError, OSError, subprocess.TimeoutExpired) as error:
        print(f"NOT MEASURED: {error}", flush=True)
        raise SystemExit(NOT_MEASURED) from error


def calibrate_until_valid(adapter: TransportAdapter, calibrate) -> dict:
    """`calibrate()`, and again while a recording of it is no measurement. The suites are judged against it: what
    spoils it is no concern of theirs, and none of them makes it good by running again. When it never was good the
    process ends as not measured, neither passed nor failed. A spoilt one leaves no file: a run of single tests takes
    the calibration it finds."""
    from .capture import WAV_DIR
    for again in range(REPEATS + 1):
        _record_the_loop(adapter)
        calibration = calibrate()
        adapter.finish_ui()
        spoilt = adapter.spoilt()
        if not spoilt:
            return calibration
        (WAV_DIR / "calibration.json").unlink(missing_ok=True)
        for what in spoilt.values():
            print(f"  [ui-path] INVALID {what}", flush=True)
        if again < REPEATS:
            adapter.ledger.repeated(len(spoilt), next(iter(spoilt.values())))
            print(f"  [ui-path] {len(spoilt)} recordings of the calibration are no measurement: it runs once more", flush=True)
    print(f"NOT MEASURED: the calibration was spoilt {REPEATS + 1} times, last {next(iter(spoilt.values()))}", flush=True)
    raise SystemExit(NOT_MEASURED)


def run_until_valid(adapter: TransportAdapter, run, takes=None):
    """`run()` a suite, and again while a recording in it is no measurement.

    That is one during which the machine did not run (core/machine.py), or the window did not, or one the UR22 recorder
    missed: up to REPEATS times more. A test keeps its result from the first run in which all its recordings were good,
    so a long suite gets through on a machine that is disturbed now and then; but one that fails on good recordings of a
    later run has failed. What is spoilt each time is entered as not measured: neither passed nor failed. A window that is slow of itself would pass for a disturbed one here: every time it was
    late is in the closing lines, and is judged by the stalls of its machine (scripts/ui-lateness.py).

    `takes`: () -> (test -> its recordings, recording -> the id of its last take, to set that id); without it the run
    counts as a whole. So it does with a spoilt recording that belongs to no test, but for a test that failed on good
    recordings of its own: no later run makes that undone.
    """
    good: dict = {}  # test -> (its result, {recording: take})
    last: dict = {}  # every test of any run -> its last result
    why: dict = {}  # test -> what spoilt it last
    for again in range(REPEATS + 1):
        _record_the_loop(adapter)
        results = run()
        adapter.finish_ui()
        spoilt = adapter.spoilt()
        tests = _by_name(results)
        last.update(tests)
        recordings, run_id_of, set_run_id = takes() if takes else ({}, lambda name: None, None)
        used = {test: adapter.ledger.takes_of(test[0], recordings, run_id_of) for test in tests}
        stray = set(spoilt) - {take for of in used.values() for take in of.values()}
        for test, result in tests.items():
            mine = set(used[test].values())
            spoils = [take for take in spoilt if take in mine] or ([] if mine and is_red(result) else list(stray))
            if is_red(result) and all(isinstance(spoilt[take], LoopLost) for take in spoils):
                spoils = []  # what the engine wrote was good, and failed
            if test in good and (spoils or is_red(good[test][0]) or not is_red(result)):
                continue
            if spoils:
                why[test] = spoilt[spoils[0]]
            else:
                good[test] = (result, used[test])
        left = [test for test in last if test not in good]
        if not spoilt or (last and not left):
            break
        for what in spoilt.values():
            print(f"  [ui-path] INVALID {what}", flush=True)
        if again == REPEATS:
            break
        adapter.ledger.repeated(len(spoilt), next(iter(spoilt.values())), [name for name, nth in left if is_red(last[name, nth])])
        print(f"  [ui-path] {len(spoilt)} recordings are no measurement: the suite runs once more for {len(left)} tests",
              flush=True)
    for test in left:
        adapter.ledger.not_measured([test[0]], why[test])
    if spoilt and not last:
        adapter.ledger.not_measured([], next(iter(spoilt.values())))
    # What is judged later goes by the recordings the kept results were measured on.
    for test, (_result, of) in good.items():
        for recording, take in of.items():
            if set_run_id is not None and used.get(test, {}).get(recording) != take:
                set_run_id(recording, take)
    return _with_tests(results, {test: good[test][0] if test in good else result for test, result in last.items()})
