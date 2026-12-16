#!/usr/bin/env python3
"""The parametric master EQ in the UI (#483): each band's frequency, gain, Q and the shelves.

End-to-end: needs the engine and one UI window with the
test harness. Held:

1. A band's point: the arrow keys move its frequency sideways (a twelfth of
   an octave) and its gain up and down (0.5 dB), + and the wheel its Q (a
   twelfth of an octave a step); a drag sideways moves only its frequency,
   a drag up only its gain. What the engine holds is read back (662 + band,
   88 + band, 670 + band).
2. The shelf switches set 678 and 679 and say so; the band's readout names
   its shape, frequency, gain and Q.
3. The curve is what the engine plays: a saw on A1 through the master EQ
   against the same note through the flat EQ, at each of its harmonics up to
   12 kHz, in two takes so that each kind keeps its own limit: two bells (a
   narrow cut, a wide boost) at most 0.1 dB from eq.ts (the core follows the
   analog bell to 0.03 dB, the method reads to 0.011 dB), the two shelves at
   most 0.5 dB (the core follows them to 0.34 dB). One limit for both would
   let a bell 0.4 dB off pass. Noise would scatter by up to 0.9 dB in the
   low thirds of an octave alone, hence the harmonics.
   Counter-proof: WORLDSYNTH_EQ_TS names an eq.ts with a wrong curve (say
   the bells' Q halved); against it this test must fail.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 WORLDSYNTH_WS_PORT=9190 python3 -m unittest test_ui_eq_parametric -v
"""
import json
import os
import pathlib
import subprocess
import time
import unittest

import numpy as np

from audio_ears.core.capture import record_and_load
from audio_ears.core.ws import engine_param_values, start_drain, ws_connect, ws_send_text
from ui_bundle import node
from ui_test import UITestClient

HERE = pathlib.Path(__file__).resolve().parent
GAIN, FREQ, Q, LOW_SHELF, HIGH_SHELF = 88, 662, 670, 678, 679  # engine.ts: eq_band_0_gain/_freq/_q, eq_low_shelf, eq_high_shelf
DESIGN = 680  # engine.ts: eq_design, 0 Classic (the eight gains only), 1 Analog (parametric)
DEFAULT_FREQS = [60, 170, 310, 600, 1000, 3000, 6000, 12000]
DEFAULT_Q = 1 / 0.71
# The curve the UI draws; a counter-proof names a wrong one here.
EQ_TS = os.environ.get("WORLDSYNTH_EQ_TS") or str(HERE / "ui/src/lib/utils/eq.ts")
OSC1_ENGINE, SAW = 10, 1
FILTER_CUTOFF, FILTER_RESO = 31, 32


def curve_db(bands, freqs):
    """eq.ts's level in dB at `freqs` for `bands`: what the curve draws (data through stdin)."""
    js = (
        "let d='';process.stdin.on('data',c=>d+=c);process.stdin.on('end',()=>{"
        "const {bands, freqs} = JSON.parse(d);"
        "import('" + EQ_TS + "').then(({eqResponseDb}) =>"
        " console.log(JSON.stringify(freqs.map(f => eqResponseDb(f, bands)))));});"
    )
    data = json.dumps({"bands": bands, "freqs": [float(f) for f in freqs]})
    out = subprocess.run([node(), "--input-type=module", "-e", js], input=data, capture_output=True, text=True, check=True, timeout=60)
    return np.array(json.loads(out.stdout))


def measured_f0(sig, sr, nominal):
    """The fundamental of a take: near `nominal` on the spectrum, refined on its 16th harmonic (parabolic peak)."""
    spec = np.abs(np.fft.rfft(sig * np.hanning(len(sig))))
    df = sr / len(sig)

    def peak(centre, half):
        lo, hi = int((centre - half) / df), int((centre + half) / df) + 1
        i = lo + int(np.argmax(spec[lo:hi]))
        a, b, c = np.log(spec[i - 1:i + 2] + 1e-30)
        return (i + 0.5 * (a - c) / (a - 2 * b + c)) * df

    f0 = peak(nominal, nominal * 0.05)
    return peak(16 * f0, f0 / 4) / 16


def harmonic_db(sig, sr, nominal, count):
    """The level in dB of harmonics 1..count of a take, each the highest bin within a quarter of f0 of k f0 (flat-top window)."""
    from scipy.signal.windows import flattop
    f0 = measured_f0(sig, sr, nominal)
    # Flat-top: a harmonic between two bins reads its level to 0.01 dB (Hann
    # loses up to 1.4 dB there, and differently in two takes a few cents apart).
    spec = np.abs(np.fft.rfft(sig * flattop(len(sig))))
    bins = np.fft.rfftfreq(len(sig), 1.0 / sr)
    out = []
    for k in range(1, count + 1):
        band = (bins > k * f0 - f0 / 4) & (bins < k * f0 + f0 / 4)
        out.append(20 * np.log10(spec[band].max() + 1e-12))
    return np.array(out), f0


class ParametricEq(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.client = UITestClient()
        cls.sock = ws_connect()
        start_drain(cls.sock)

    @classmethod
    def tearDownClass(cls):
        try:
            ws_send_text(cls.sock, json.dumps({"cmd": "reset"}))
            cls.sock.close()
        finally:
            cls.client.close()

    def setUp(self):
        # Waits until the page has taken the whole state over. With a reset and a fixed pause it came later on a busy
        # machine, while a number was being typed: the page builds the section anew on it, and the open field was gone.
        self.client.init()
        # Frequency, Q and the shelves act in Analog; the tests of them set it (the default is Classic).
        self.engine(DESIGN, 1)
        end = time.monotonic() + 5
        while self.client.control_state(["field-eq-freq"])["field-eq-freq"]["disabled"]:
            self.assertLess(time.monotonic(), end, "the window does not show Analog")
            time.sleep(0.05)

    def engine(self, pid, val):
        ws_send_text(self.sock, json.dumps({"cmd": "set_param", "id": pid, "val": val}))

    def held(self, *ids):
        return engine_param_values(list(ids))

    def test_keys_and_wheel_move_frequency_gain_and_q(self):
        h = "handle-eq-band-3"
        for _ in range(12):
            self.client.key("ArrowRight", testid=h)
        for _ in range(6):
            self.client.key("ArrowUp", testid=h)
        for _ in range(12):
            self.client.key("+", testid=h)
        time.sleep(0.4)
        v = self.held(FREQ + 2, GAIN + 2, Q + 2)
        self.assertAlmostEqual(v[FREQ + 2], 620, delta=1.0, msg=f"an octave up from 310 Hz: {v}")
        self.assertAlmostEqual(v[GAIN + 2], 3.0, delta=0.01, msg=str(v))
        self.assertAlmostEqual(v[Q + 2], 2 * DEFAULT_Q, delta=0.01, msg=str(v))
        self.client.wheel(h, delta_y=-100, count=12)
        time.sleep(0.4)
        q = self.held(Q + 2)[Q + 2]
        self.assertAlmostEqual(q, 4 * DEFAULT_Q, delta=0.02, msg="twelve notches up double the Q")
        self.assertEqual(("620 Hz", "+3.0 dB", f"{q:.2f}"), self.fields(3))

    def fields(self, band):
        """What the three number fields say, with `band` the one that is chosen."""
        names = ["field-eq-freq", "field-eq-gain", "field-eq-q"]
        state = self.client.control_state([f"radio-eq-band-{band}", *names], valuetext=True)
        self.assertTrue(state[f"radio-eq-band-{band}"]["on"], f"band {band} is chosen: {state}")
        return tuple(state[name]["valuetext"] for name in names)

    def test_the_number_fields_set_the_band_that_is_chosen_and_no_other(self):
        before = self.held(*range(FREQ, FREQ + 8), *range(GAIN, GAIN + 8), *range(Q, Q + 8))
        self.client.click(testid="radio-eq-band-6")
        # A tenth of a dB is one, by the number and by the fine step of the keys: only a drag goes to 0 near the line.
        self.client.set_knob(testid="field-eq-gain", value=0.1)
        time.sleep(0.4)
        self.assertAlmostEqual(self.held(GAIN + 5)[GAIN + 5], 0.1, delta=1e-4)
        for key, gain in (("ArrowDown", 0.0), ("ArrowUp", 0.1), ("ArrowUp", 0.2)):
            self.client.key(key, testid="handle-eq-band-6", modifiers=["shift"])
            time.sleep(0.3)
            self.assertAlmostEqual(self.held(GAIN + 5)[GAIN + 5], gain, delta=1e-4 if gain else 0.0, msg=key)
        for field, value in (("field-eq-freq", 3456.7), ("field-eq-gain", -4.3), ("field-eq-q", 2.345)):
            self.client.set_knob(testid=field, value=value)
        time.sleep(0.4)
        after = self.held(*before)
        self.assertAlmostEqual(after[FREQ + 5], 3456.7, delta=0.01)
        self.assertAlmostEqual(after[GAIN + 5], -4.3, delta=1e-4)
        self.assertAlmostEqual(after[Q + 5], 2.345, delta=1e-4)
        mine = (FREQ + 5, GAIN + 5, Q + 5)
        self.assertEqual({n: v for n, v in before.items() if n not in mine}, {n: v for n, v in after.items() if n not in mine})
        self.client.dblclick(testid="field-eq-freq")
        self.client.fill("field-eq-freq-typed", "1.5k")
        self.client.key("Enter", testid="field-eq-freq-typed")
        time.sleep(0.4)
        self.assertAlmostEqual(self.held(FREQ + 5)[FREQ + 5], 1500.0, delta=0.01)
        self.client.screenshot("eq-number-fields")

    def test_a_typed_number_goes_to_the_band_it_was_typed_for(self):
        """Typed for band 2 and not ended with Enter; then the hand goes on to the point of band 7: by a press, the wheel or the keys."""
        ways = {
            "press": lambda h: self.client.draw([[0, 0], [0, 0]], testid=h, pixels=True),
            "wheel": lambda h: self.client.wheel(h, delta_y=-100, count=1),
            "keys": lambda h: None,
        }
        mine, other, h = 2, 7, "handle-eq-band-7"
        ids = [*range(FREQ, FREQ + 8), *range(GAIN, GAIN + 8), *range(Q, Q + 8)]
        for way, go in ways.items():
            for field, text, base, value in (("freq", "1 234", FREQ, 1234.0), ("gain", "-6.5", GAIN, -6.5), ("q", "3.21", Q, 3.21)):
                with self.subTest(way=way, field=field):
                    self.setUp()
                    self.client.click(testid=f"radio-eq-band-{mine}")
                    before = self.held(*ids)
                    self.client.dblclick(testid=f"field-eq-{field}")
                    self.client.fill(f"field-eq-{field}-typed", text)
                    go(h)
                    # The point gets the keyboard, as a press or Tab gives it; a key it has no use for.
                    told = self.client.key("Tab", testid=h)
                    time.sleep(0.4)
                    after = self.held(*ids)
                    self.assertAlmostEqual(after[base + mine - 1], value, delta=1e-3, msg="the band it was typed for")
                    if way == "wheel":  # its own work: the Q of the point it turned over
                        self.assertAlmostEqual(after.pop(Q + other - 1), DEFAULT_Q * 2 ** (1 / 12), delta=1e-3)
                        before.pop(Q + other - 1)
                    for n in after:
                        if n != base + mine - 1:
                            self.assertAlmostEqual(after[n], before[n], delta=0.02, msg=f"parameter {n} was not typed")
                    self.assertTrue(self.client.control_state([f"radio-eq-band-{other}"])[f"radio-eq-band-{other}"]["on"], "the other band is chosen")
                    self.assertEqual(told.get("focused"), h, "and its point has the keyboard")

    def curve_box(self):
        """Where the curve's drawing stands in the window, and its size: the middles of two points that nobody moves."""
        there = {entry["testid"]: (entry["x"], entry["y"]) for entry in self.client.controls()}
        return there["handle-eq-band-3"], there["handle-eq-band-6"]

    def test_a_point_goes_its_whole_way_also_while_it_shrinks_and_the_curve_stands_still(self):
        # A point that is chosen is drawn larger; choosing another band lets it shrink for a tenth of a second.
        box, per_pixel = self.curve_box(), None
        for band, other in ((5, 2), (1, 8), (8, 1), (5, 4)) * 2:
            h = f"handle-eq-band-{band}"
            self.client.click(testid=f"radio-eq-band-{band}")
            for field, value in (("field-eq-freq", 12345.6), ("field-eq-gain", 9.0), ("field-eq-q", 10.0)):
                self.client.set_knob(testid=field, value=value)  # the longest texts of the fields
            time.sleep(0.4)
            self.assertEqual(self.curve_box(), box, f"the texts of band {band} move the curve")
            self.client.click(testid=f"radio-eq-band-{other}")
            unit = self.client.control_state([h], reach=True)[h]["unit"]
            self.client.draw([[0, 0], [0, -4.5 * unit], [0, -9.0 * unit]], testid=h, pixels=True)
            time.sleep(0.4)
            per_pixel = 1 / abs(unit)
            self.assertAlmostEqual(self.held(GAIN + band - 1)[GAIN + band - 1], 0.0, delta=per_pixel, msg=f"band {band} from +9 dB to 0")
            self.assertEqual(self.curve_box(), box, f"a drag of band {band} moves the curve")

    def test_a_drag_moves_only_what_it_goes_along(self):
        h = "handle-eq-band-5"
        self.client.draw([[0.5, 0.5], [2.0, 0.5], [4.0, 0.5]], testid=h)
        time.sleep(0.4)
        v = self.held(FREQ + 4, GAIN + 4)
        self.assertGreater(v[FREQ + 4], 1000 * 1.05, f"sideways: a higher frequency {v}")
        self.assertEqual(v[GAIN + 4], 0.0, f"sideways leaves the gain: {v}")
        f_after = v[FREQ + 4]
        self.client.draw([[0.5, 0.5], [0.5, -1.0], [0.5, -3.0]], testid=h)
        time.sleep(0.4)
        v = self.held(FREQ + 4, GAIN + 4)
        self.assertGreater(v[GAIN + 4], 0.5, f"upwards: more gain {v}")
        self.assertAlmostEqual(v[FREQ + 4], f_after, delta=0.05, msg=f"upwards leaves the frequency: {v}")

    def test_the_design_switch_sends_classic_and_analog(self):
        self.client.click(testid="btn-eq-design-classic")
        time.sleep(0.3)
        self.assertEqual(self.held(DESIGN)[DESIGN], 0.0)
        state = self.client.control_state(["btn-eq-design-classic", "btn-eq-design-analog"])
        self.assertEqual((True, False), (state["btn-eq-design-classic"]["on"], state["btn-eq-design-analog"]["on"]), state)
        self.client.click(testid="btn-eq-design-analog")
        time.sleep(0.3)
        self.assertEqual(self.held(DESIGN)[DESIGN], 1.0)

    def test_in_classic_frequency_q_and_shelves_are_seen_and_do_nothing(self):
        # The engine's Classic plays the eight bells at fixed places: the editor shows those and
        # leaves the parametric settings as they are, for Analog.
        self.engine(FREQ, 1000.0)
        self.engine(DESIGN, 0)
        time.sleep(0.4)
        h = "handle-eq-band-1"
        for _ in range(12):
            self.client.key("ArrowRight", testid=h)
            self.client.key("+", testid=h)
        self.client.key("ArrowUp", testid=h)
        self.client.click(testid="btn-eq-low-shelf")
        time.sleep(0.4)
        v = self.held(FREQ, Q, LOW_SHELF, GAIN)
        self.assertEqual(1000.0, v[FREQ], f"Classic leaves the frequency: {v}")
        self.assertAlmostEqual(DEFAULT_Q, v[Q], delta=1e-3, msg=f"Classic leaves the Q: {v}")
        self.assertEqual(0.0, v[LOW_SHELF], f"Classic leaves the shelf: {v}")
        self.assertEqual(0.5, v[GAIN], f"the gain acts in Classic as well: {v}")
        self.assertEqual(("60 Hz", "+0.5 dB", "1.41"), self.fields(1), "the band where Classic plays it, not at its stored 1000 Hz")
        state = self.client.control_state(["field-eq-freq", "field-eq-gain", "field-eq-q"])
        self.assertEqual([True, False, True], [state[name]["disabled"] for name in ("field-eq-freq", "field-eq-gain", "field-eq-q")])
        self.client.assert_state("element_exists", True, selector='[data-testid="btn-eq-low-shelf"][aria-disabled="true"]')
        self.client.screenshot("wp483-eq-classic")

    def test_the_shelf_switches(self):
        for testid, pid in (("btn-eq-low-shelf", LOW_SHELF), ("btn-eq-high-shelf", HIGH_SHELF)):
            self.client.click(testid=testid)
            time.sleep(0.3)
            self.assertEqual(self.held(pid)[pid], 1.0, testid)
            self.assertTrue((self.client.control_state([testid])[testid] or {}).get("on"), f"{testid} shows it is on")
        self.client.key("ArrowUp", testid="handle-eq-band-1")
        time.sleep(0.3)
        self.client.assert_state("element_exists", True, selector='[data-testid="handle-eq-band-1"][aria-label^="Band 1 (low shelf)"]')
        self.client.screenshot("wp483-eq-parametric")
        self.client.click(testid="btn-eq-low-shelf")
        time.sleep(0.3)
        self.assertEqual(self.held(LOW_SHELF)[LOW_SHELF], 0.0)

    def take(self, name, note):
        send = lambda t: ws_send_text(self.sock, t)
        ws_send_text(self.sock, json.dumps({"cmd": "note_on", "id": note, "val": 100}))
        time.sleep(0.5)
        sig, sr = record_and_load(send, name, 2.0)
        ws_send_text(self.sock, json.dumps({"cmd": "note_off", "id": note, "val": 0}))
        time.sleep(0.4)
        mono = sig.mean(axis=1) if sig.ndim == 2 else sig
        self.assertGreater(20 * np.log10(np.sqrt(np.mean(mono ** 2)) + 1e-12), -60, f"{name}: not silent")
        return mono, sr

    def curve_against_engine(self, name, setting, shelves):
        """The shaped take against the flat one at each harmonic of A1, less eq.ts's curve:
        (harmonics, recorded dB, curve dB, shared offset). setting: (band, freq, gain, Q)."""
        # A saw on A1 (55 Hz): a harmonic every 55 Hz up to 12 kHz, the same in
        # both takes, so at each harmonic the shaped take against the flat one
        # is the EQ's gain there, without the scatter of noise. The filter is
        # left open; what follows the EQ divides out.
        for pid, val in ((OSC1_ENGINE, SAW), (FILTER_CUTOFF, 20000), (FILTER_RESO, 0.0)):
            self.engine(pid, val)
        for b in range(8):
            self.engine(GAIN + b, 0.0)
        self.engine(LOW_SHELF, 0)
        self.engine(HIGH_SHELF, 0)
        time.sleep(0.4)
        flat, sr = self.take(f"wp483-eq-{name}-flat", 33)
        for b, f, g, q in setting:
            self.engine(FREQ + b, f)
            self.engine(GAIN + b, g)
            self.engine(Q + b, q)
        self.engine(LOW_SHELF, 1 if shelves else 0)
        self.engine(HIGH_SHELF, 1 if shelves else 0)
        time.sleep(0.6)
        shaped, sr = self.take(f"wp483-eq-{name}-shaped", 33)
        bands = [{"freq": f, "gainDb": g, "q": q,
                  "shape": ("lowShelf" if b == 0 else "highShelf" if b == 7 else "bell") if shelves else "bell"}
                 for b, f, g, q in setting]
        f0 = 55.0
        count = int(12000 / f0)
        shaped_db, f0_shaped = harmonic_db(shaped, sr, f0, count)
        flat_db, f0_flat = harmonic_db(flat, sr, f0, count)
        rec = shaped_db - flat_db
        harmonics = np.arange(1, count + 1) * f0_shaped
        want = curve_db(bands, harmonics)
        off = float(np.median(rec - want))
        err = np.abs(rec - want - off)
        print(f"{name}: f0 {f0_flat:.3f} Hz flat, {f0_shaped:.3f} Hz shaped; curve against engine at {count} harmonics:"
              f" worst {err.max():.3f} dB at {harmonics[err.argmax()]:.0f} Hz, shared offset {off:.3f} dB")
        return harmonics, rec, want, off, err

    def check_curve(self, name, setting, shelves, limit_db):
        harmonics, rec, want, off, err = self.curve_against_engine(name, setting, shelves)
        self.assertLessEqual(abs(off), 0.5, f"{name}: the EQ adds no level of its own outside its bands")
        i = int(err.argmax())
        self.assertLessEqual(err[i], limit_db,
                             f"{name} at {harmonics[i]:.0f} Hz: recorded {rec[i] - off:.3f}, curve {want[i]:.3f} dB (limit {limit_db} dB)")

    def test_the_bells_are_what_the_engine_plays(self):
        # Two bells, the shelves off: a narrow cut and a wide boost, each with its own Q.
        self.check_curve("bells", [(3, 900, -6.0, 4.0), (5, 3000, 5.0, 0.7)], shelves=False, limit_db=0.1)

    def test_the_shelves_are_what_the_engine_plays(self):
        self.check_curve("shelves", [(0, 120, 6.0, DEFAULT_Q), (7, 6000, 4.0, 1.0)], shelves=True, limit_db=0.5)


if __name__ == "__main__":
    unittest.main()
