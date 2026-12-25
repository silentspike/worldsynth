"""The No-Order test of the fx_order suite, on a model of the engine and of the window's waiting values.

The suite sent a number that is no order and asked for the order that was fixed, which the engine stopped doing when it
began to refuse a choice there is not. Inside the engine the test was red; through the window it was green, and
wrongly: a value waits there until the next note, so the number that is none took the place of the order before it, and
the reverb never came to the front.
"""
import json

import numpy as np
import pytest

from audio_ears.suites import fx_order

SR = 48000
FIXED, REVERB_FIRST = fx_order.order_number(fx_order.FIXED), fx_order.order_number(fx_order.REVERB_FIRST)


def notes(between_db):
    """The second note, and the two tones a distortion makes of both, together `between_db` against it."""
    t = np.arange(int(fx_order.RECORD_S * SR)) / SR
    f1, f2 = fx_order.note_hz(fx_order.FIRST_NOTE), fx_order.note_hz(fx_order.SECOND_NOTE)
    each = 10.0 ** (between_db / 20.0) / np.sqrt(2.0)
    x = 0.5 * (np.sin(2 * np.pi * f2 * t) + each * (np.sin(2 * np.pi * (2 * f1 - f2) * t) + np.sin(2 * np.pi * (f2 - f1) * t)))
    return x, x, SR


class Desk:
    """An engine that has an order of its effects, and an adapter through which a value waits for the next note."""
    fixture: dict = {}

    def __init__(self, waits, no_order="refused", loses=()):
        self.waits, self.no_order, self.loses = waits, no_order, loses
        self.order, self.waiting, self.takes, self.distorted = FIXED, {}, {}, False

    def take(self, number):
        if number in self.loses:
            return
        if 0 <= number < fx_order.FX_ORDERS:
            self.order = int(number)
        elif self.no_order == "fixed":
            self.order = FIXED

    def set_param(self, param_id, value):
        self.waiting[param_id] = value
        if not self.waits:
            self.flush_ui()

    def flush_ui(self):
        for param_id, value in self.waiting.items():
            if param_id == fx_order.PARAM_ORDER:
                self.take(value)
            elif param_id == fx_order.PARAM_DIST_MIX:
                self.distorted = value > 0
        self.waiting = {}

    def reset(self):
        self.order, self.waiting, self.distorted = FIXED, {}, False

    def note_on(self, *_):
        self.flush_ui()

    def note_off(self, *_):
        pass

    def ws_send(self, _text):
        pass


def run(monkeypatch, desk):
    monkeypatch.setattr(fx_order.time, "sleep", lambda _s: None)
    monkeypatch.setattr(fx_order, "engine_param_values", lambda ids: {fx_order.PARAM_ORDER: float(desk.order)})
    monkeypatch.setattr(fx_order, "ws_connect", lambda: type("Socket", (), {"close": lambda self: None})())
    monkeypatch.setattr(fx_order, "ws_send_text", lambda _s, text: desk.take(json.loads(text)["val"]))
    monkeypatch.setattr(fx_order, "record_raw", lambda _send, name, _s: desk.takes.update(
        {name: notes(-12.0 if desk.distorted and desk.order == REVERB_FIRST else -45.0)}) or name)
    monkeypatch.setattr(fx_order, "load_capture", lambda path: desk.takes[path])
    results = {result["name"]: result for result in fx_order.run_fx_order_suite(desk, {})}
    return results["No-Order"], results


@pytest.mark.parametrize("waits", [False, True], ids=["to the engine", "through the window"])
def test_an_engine_that_refuses_the_number_keeps_the_reverb_in_front(monkeypatch, waits):
    result, results = run(monkeypatch, Desk(waits))
    assert result["passed"] and result["objective_score"] == 10, result["detail"]
    assert result["held"] == (REVERB_FIRST, REVERB_FIRST)
    assert results["Dist-Reverb"]["passed"] and results["Reverb-Dist"]["passed"]


@pytest.mark.parametrize("waits", [False, True], ids=["to the engine", "through the window"])
def test_an_engine_that_falls_back_to_the_fixed_order_fails(monkeypatch, waits):
    result, _ = run(monkeypatch, Desk(waits, no_order="fixed"))
    assert not result["passed"] and result["objective_score"] == 0
    assert f"left order {REVERB_FIRST} for {FIXED}" in result["detail"]


def test_an_order_that_never_arrived_gives_no_verdict(monkeypatch):
    result, _ = run(monkeypatch, Desk(True, loses=(REVERB_FIRST,)))
    assert not result["passed"] and result["detail"].startswith(f"no verdict, the engine held order {FIXED} and not {REVERB_FIRST}")


def judged(no_order_db, held):
    takes = {"fxo_dist_reverb": notes(-45.0), "fxo_reverb_dist": notes(-12.0), "fxo_no_order": notes(no_order_db), fx_order.REFERENCE: notes(-45.0)}
    return next(result for result in fx_order.judge(takes.get, held) if result["name"] == "No-Order")


def test_the_sound_and_the_number_both_have_to_say_it():
    kept = (REVERB_FIRST, REVERB_FIRST)
    assert judged(-12.0, kept)["objective_score"] == 10
    assert judged(-34.0, kept)["objective_score"] == 0, "within its own bound, but not 20 dB above the other order"
    assert judged(-45.0, kept)["objective_score"] == 0, "the number stayed, the sound is that of the fixed order"
    assert judged(-12.0, (REVERB_FIRST, FIXED))["objective_score"] == 0
    assert judged(-12.0, None)["detail"].startswith("no verdict, the engine held order (no answer)")


def test_the_copy_over_the_interface_is_judged_with_what_the_engine_held(monkeypatch):
    from audio_ears.core import capture
    takes = {"fxo_dist_reverb": notes(-45.0), "fxo_reverb_dist": notes(-12.0), "fxo_no_order": notes(-12.0), fx_order.REFERENCE: notes(-45.0)}
    monkeypatch.setattr(capture, "load_ur22_segment", lambda name, calibration=None: takes.get(name))
    result = {"name": "No-Order", "held": (REVERB_FIRST, REVERB_FIRST)}
    fx_order.score_ur22_semantic([result], {})
    assert result["ur22_score"] == 10
    lost = {"name": "No-Order", "held": (FIXED, FIXED)}
    fx_order.score_ur22_semantic([lost], {})
    assert lost["ur22_score"] == 0 and lost["ur22_detail"].startswith("no verdict")
