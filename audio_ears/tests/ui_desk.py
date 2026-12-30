"""An engine and a UI in front of it, for the tests of the UI path: every control can be wired to any parameter."""
import json
import time

from audio_ears.core.fx_order import order_number, order_of


class Ran:
    """The machine as it runs when nothing disturbs it; `spoils`: recording times (the how many-th) it did not run in;
    `at_fault`: it is why a window on it was late."""

    def __init__(self, spoils=lambda nth: False, at_fault=True):
        self.spoils, self.asked, self.at_fault = spoils, 0, at_fault

    def start(self):
        pass

    def verdict(self, start, end):
        self.asked += 1
        return "the machine stood still for 1.00 s" if self.spoils(self.asked) else None

    def excuses(self, begin, end):
        return self.at_fault


TABS = ("tab-", "btn-wavetable-key-", "radio-eq-band-")  # what shows other controls in the place of those there
CHIP_WIDTH, CHIP_STEP = 40.0, 50.0  # a chip of the order of the effects, and from one to the next


class Desk:
    """`controls`: testid → {"param", "kind", and for a knob "min", "max", "step"}.

    A knob holds its value to its range and steps and sends it to ITS parameter, as the real one does; `testids` not
    in `controls` are not in the page. The client half is what TransportAdapter uses of UITestClient."""

    def __init__(self, controls: dict, values: dict | None = None):
        self.controls = controls
        self.engine: dict[int, float] = dict(values or {})
        self.init_state: dict[int, float] = dict(self.engine)  # what INIT brings
        self.defaults: dict[int, float] = dict(self.engine)  # what INIT has to bring
        self.init_works = True
        self.log: list[tuple] = []  # what reached the engine: ("ui" or "raw", what, number, value)
        self.drags: list[tuple] = []
        self.keys: list[tuple] = []
        self.batches: list[list[dict]] = []
        self.rides: list[tuple] = []
        self.ride_late: dict[int, float] = {}
        self.clicks: list[str] = []
        self.seen: list[dict] = []
        self.layer = 0
        self.shared: set[int] = set()  # parameters of layer A that every layer is read with
        self._seq = 0
        self._event_log: list[tuple] = []
        self.told: dict[int, list[tuple[float, float]]] = {}  # what the engine tells the others, with its time
        self.alive = True
        self.machine = Ran()
        self.gaps: list[tuple[float, float]] = []  # when the page stood still, time.time()
        self.tab = "tab-lfo-lfo"  # controls with a "tab" are in the page while that one is open
        self.late_s = 0.0  # how much later than sent the engine hears of it
        self.cells: dict[str, tuple[int, int]] = {}  # the matrix: test id → (source, destination) the cell is wired to
        self.route: int | None = None  # the slot whose amount is open
        self.reach = (-12.0, 12.0, 0.01)  # of an amount

    # ── the engine ──
    def send(self, text: str) -> None:
        message = json.loads(text)
        if message["cmd"] == "set_param":
            self.engine[message["id"]] = float(message["val"])
        elif message["cmd"] in ("reset", "preset_load"):
            self.engine = dict(self.init_state)
        self.log.append(("raw", message["cmd"], message.get("id"), message.get("val")))

    def read(self, layer: int) -> dict[int, float]:
        """What the engine says of a layer: its own values, under the numbers they have in layer A."""
        own = {number - 1000 * layer: value for number, value in self.engine.items() if number // 1000 == layer}
        return {number: self.engine[number] for number in self.shared} | own

    def _from_ui(self, control: dict, value: float) -> None:
        if control.get("dead"):
            return
        number = 1000 * self.layer + control["param"]
        self.engine[number] = float(value)
        self.log.append(("ui", "set_param", number, float(value)))
        self.told.setdefault(number, []).append((time.monotonic() + self.late_s, float(value)))
        for other, brought in control.get("brings", {}).items():
            self.engine[1000 * self.layer + other] = brought

    # ── who listens (core/arrivals.py) ──
    def start(self) -> None:
        pass

    def of(self, param_id: int) -> list[tuple[float, float]]:
        return self.told.get(param_id, [])

    def forget(self) -> None:
        self.told.clear()

    # ── the UI ──
    def _drain_buffer(self) -> None:
        pass

    def _ws_send(self, command: dict) -> None:
        self.seen.append(command)
        if command.get("action") in ("note_on", "note_off"):
            self.log.append(("ui", command["action"], command.get("note"), command.get("velocity")))
        elif command.get("action") in ("chord", "chord_off"):
            self.log.append(("ui", command["action"], tuple(command["notes"]), command.get("velocity")))
        elif command.get("action") in ("set_knob", "select", "click"):
            self._apply(command)

    def click(self, text=None, selector=None, *, testid=None, instant=False) -> dict:
        self.clicks.append(testid)
        self.log.append(("ui", "click", testid, None))
        if testid and testid.startswith("radio-layer-"):
            self.layer = "abcd".index(testid[-1])
        if testid == "btn-header-init" and self.init_works:
            self.engine = dict(self.init_state)
        if testid and testid.startswith(TABS):
            self.tab = testid
        if testid in self.cells or testid == "btn-mod-delete":
            return self._matrix(testid)
        control = self._in_page(testid)
        if control is not None and control.get("disabled"):
            return {"ok": True}  # a disabled button takes the click and does nothing
        if control is not None and control["kind"] == "toggle":
            on, off = control.get("on", 1.0), control.get("off", 0.0)
            self._from_ui(control, off if self._holds(control) == on else on)
        elif control is not None and control["kind"] == "choice":
            # A row that only adds: a button of what is in use already sets nothing.
            if not control.get("adds") or control["sets"] > self._holds(control):
                self._from_ui(control, control["sets"])
        elif control is not None and control["kind"] == "less":
            if self._holds(control) > 1:
                self._from_ui(control, self._holds(control) - 1)
        elif control is None and not testid.startswith(("radio-layer-", "btn-header-init", *TABS)):
            raise RuntimeError("Element not found")
        return {"ok": True}

    def init(self) -> dict:
        return self.click(testid="btn-header-init")

    def ride(self, testid, points, events=()) -> list[float]:
        """As the page does it: the notes to the engine, then each value by the control. `ride_late`: value → ms."""
        self.rides.append((testid, points, list(events)))
        if self._in_page(testid) is None:
            raise RuntimeError(f'Knob not found: "{testid}"')
        for _ms, value in points:
            self._apply({"action": "set_knob", "testid": testid, "value": value, "instant": True})
        return [ms + self.ride_late.get(i, 0.0) for i, (ms, _value) in enumerate(points)]

    # ── the matrix, as ModMatrix.svelte does it ──
    def _slot(self, slot: int, values: tuple | None = None) -> tuple[float, float, float]:
        numbers = [1000 * self.layer + 220 + 3 * slot + field for field in range(3)]
        for number, value in zip(numbers, values or ()):
            self.engine[number] = float(value)
            self.log.append(("ui", "set_param", number, float(value)))
        return tuple(self.engine.get(number, 0.0) for number in numbers)

    def _matrix(self, testid: str) -> dict:
        on = {slot: self._slot(slot) for slot in range(8) if abs(self._slot(slot)[2]) > 1e-3}
        if testid == "btn-mod-delete":
            if self.route is None:
                raise RuntimeError("Element not found")
            self._slot(self.route, (0, 0, 0))
            self.route = None
            return {"ok": True}
        if self.tab == "tab-lfo-draw":
            raise RuntimeError("Element not found")
        there = next((slot for slot, route in on.items() if route[:2] == self.cells[testid]), None)
        free = next((slot for slot in range(8) if slot not in on), None)
        if there is not None:
            self.route = there
        elif free is not None:
            self._slot(free, (*self.cells[testid], 0.5))
        return {"ok": True}

    def _in_page(self, testid: str) -> dict | None:
        # One test id may stand behind two tabs, each time for a parameter of its own: then it is a list.
        here = self.controls.get(testid) or []
        return next((control for control in (here if isinstance(here, list) else [here]) if control.get("tab", self.tab) == self.tab
                     and control.get("shown", lambda _engine: True)(self.read(self.layer))
                     and all(self.read(self.layer).get(number) == value for number, value in control.get("needs", {}).items())), None)

    def _chip_left(self, control: dict) -> float:
        return order_of(self._holds(control)).index(control["effect"]) * CHIP_STEP

    def _holds(self, control: dict) -> float:
        return self.read(self.layer).get(control["param"], 0.0)

    def control_state(self, testids, valuetext=False, reach=False) -> dict:
        states = {}
        for testid in testids:
            if testid == "input-mod-amount" and self.route is not None:
                low, high, step = self.reach
                states[testid] = {"value": self._slot(self.route)[2], "min": low, "max": high, "step": step, "height": 12.0, "disabled": False}
                continue
            control = self._in_page(testid)
            if control is None:
                states[testid] = None
                continue
            held = self._holds(control)
            if control["kind"] == "chip":
                states[testid] = {"left": self._chip_left(control), "width": CHIP_WIDTH}
            elif control["kind"] == "toggle":
                states[testid] = {"on": held == control.get("on", 1.0)}
            elif control["kind"] == "choice":
                states[testid] = {"on": held == control["sets"]}
            elif control["kind"] == "select":
                texts = control["values"]
                states[testid] = {"text": texts[int(held)] if 0 <= held < len(texts) else ""} if isinstance(texts, list) else {
                    "text": next((text for text, value in texts.items() if value == held), "")}
            else:
                states[testid] = {"value": held, "min": control.get("min"), "max": control.get("max"),
                                  "step": control.get("step"), "height": control.get("height", 24.0)}
                if "unit" in control:
                    states[testid]["unit"] = control["unit"]
            states[testid]["disabled"] = bool(control.get("disabled"))
        return states

    def page_gaps(self) -> list[tuple[float, float]]:
        return list(self.gaps)

    def page_clock(self, at: float) -> float:
        return at + 1000.0  # its machine is that much ahead

    def run_batch(self, commands, timeout=20.0) -> dict:
        self.batches.append([dict(command) for command in commands])
        return {"ok": True, "errors": [{**command, "error": "not found"} for command in commands if not self._apply(command)]}

    def _apply(self, command: dict) -> bool:
        if command["testid"] == "input-mod-amount" and self.route is not None:
            low, high, step = self.reach
            amount = min(high, max(low, round(float(command["value"]) / step) * step))
            self._slot(self.route, (*self._slot(self.route)[:2], amount))
            return True
        control = self._in_page(command["testid"])
        if command["action"] == "click" and control is None and not command["testid"].startswith(("tab-", "radio-")):
            return False
        if command["action"] == "click":
            self.click(testid=command["testid"])
        elif control is None:
            return False
        elif command["action"] == "select":
            texts = control["values"]
            self._from_ui(control, texts.index(command["value"]) if isinstance(texts, list) else texts[command["value"]])
        else:
            low, high, step = control.get("min", 0.0), control.get("max", 1.0), control.get("step", 0.01)
            value = float(command["value"])
            if step:
                value = round((value - low) / step) * step + low
            self._from_ui(control, min(high, max(low, value)))
        return True

    def key(self, key, *, testid=None) -> dict:
        control = self._in_page(testid)
        if control is None:
            raise RuntimeError(f'Control not found: "{testid}"')
        self.keys.append((testid, key))
        if key == "Home" and "home" in control:
            self._from_ui(control, control["home"])
        return {"ok": True}

    def draw(self, points, *, testid=None, pixels=False) -> dict:
        control = self._in_page(testid)
        if control is None:
            raise RuntimeError("Draw canvas not found")
        self.drags.append((testid, points))
        if control["kind"] == "chip":
            order = order_of(self._holds(control))
            x = self._chip_left(control) + points[-1][0] * CHIP_WIDTH
            others = [kind for kind in order if kind != control["effect"]]
            place = sum(1 for other in others if order.index(other) * CHIP_STEP + CHIP_WIDTH / 2 < x)
            others.insert(place, control["effect"])
            self._from_ui(control, float(order_number(others)))
        elif control["kind"] == "step":
            # Its last pixel is off; a partial that swings the other way round keeps its way (WavetableEditor.svelte).
            size = 1.0 - points[-1][1]
            size = 0.0 if size < 1.0 / control.get("height", 24.0) else size
            self._from_ui(control, -size if size and self._holds(control) < 0.0 else size)
        else:
            # A pointer stands on whole pixels.
            # It is drawn smaller here than when it was asked for its height: one chosen before shrinks meanwhile.
            height = control.get("height", 24.0)
            travel = round((points[-1][1] - points[0][1]) * (1.0 if pixels else height / 1.2))
            self._from_ui(control, self._holds(control) + travel / control.get("drawn", control["unit"]))
            control["height"] = 1.6 * control.get("at_rest", height)  # touched, it is drawn larger
        return {"ok": True}


def desk_of(fixture: dict, values: dict | None = None) -> Desk:
    """The page as the fixture describes it, every control on the parameter it is listed under."""
    page: dict[str, dict] = {}
    for number, testid in fixture.get("ui_knobs", {}).items():
        page[testid] = {"param": int(number), "kind": "knob", "min": -20000.0, "max": 20000.0, "step": 0.0}
    for table in ("ui_selects", "ui_waveform_selects"):
        for number, entry in fixture.get(table, {}).items():
            page[entry["testid"]] = {"param": int(number), "kind": "select", "values": entry["values"]}
    for number, entry in fixture.get("ui_points", {}).items():
        page[entry["testid"]] = {"param": int(number), "kind": "point", "height": 10.0, "unit": -8.6,
                                 **({"home": entry["home"]} if "home" in entry else {})}
    for number, testid in fixture.get("ui_step_cells", {}).items():
        page[testid] = {"param": int(number), "kind": "step", "height": 50.0}
    return Desk(page, {**{control["param"]: 0.0 for control in page.values()}, **(values or {})})
