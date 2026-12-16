#!/usr/bin/env python3
"""The points of the EQ and the bends of the two envelopes are dragged in the UI, from where they stand to where they are set;
the bars of the user's wavetable are drawn on at the height of their value.

Run: python3 -m unittest test_ui_points -v
"""
import unittest

from audio_ears.core.engine_defaults import engine_defaults, engine_ranges
from audio_ears.core.fixtures import load_fixture
from audio_ears.core.transport import TransportAdapter
from audio_ears.tests.ui_desk import Desk

HEIGHT = 10.0  # of a point nobody touched, in pixels
PER_DB = 206.0 / 24.0  # pixels for one dB: the plot is 206 high for 24 dB


class Points(unittest.TestCase):
    def setUp(self):
        fixture = load_fixture()
        self.points = {number: entry for number, entry in fixture["ui_points"].items()}
        self.desk = Desk({entry["testid"]: {"param": number, "kind": "point", "height": HEIGHT, "at_rest": HEIGHT, "unit": -PER_DB}
                          for number, entry in self.points.items()}, {number: 0.0 for number in self.points})
        self.adapter = TransportAdapter(self.desk.send, client=self.desk, fixture=fixture, read_layer=self.desk.read)
        self.adapter._ui_layer = 0

    def set(self, number, gain):
        self.adapter.set_param(number, gain)
        self.adapter.flush_ui()

    def test_a_gain_is_a_drag_from_where_the_point_stands(self):
        self.set(92, 12.0)
        self.set(92, -12.0)
        (first_id, first), (second_id, second) = self.desk.drags
        self.assertEqual(first_id, "handle-eq-band-5")
        self.assertEqual(first[0], [0.5, 0.5])
        self.assertAlmostEqual(first[-1][1], 0.5 - 12.0 * PER_DB / HEIGHT, places=5)   # up
        self.assertAlmostEqual(second[-1][1], 0.5 + 24.0 * PER_DB / (1.6 * HEIGHT), places=5)  # down, from +12, in heights of the point now larger
        self.assertEqual(self.adapter.ledger.errors, [])
        self.assertAlmostEqual(self.desk.engine[92], -12.0, delta=0.12)  # a pixel

    def test_many_values_before_a_flush_are_one_drag_to_the_last(self):
        for gain in (3.0, 6.0):
            self.adapter.set_param(88, gain)
        self.set(88, 9.0)
        self.assertEqual(len(self.desk.drags), 1)
        self.assertAlmostEqual(self.desk.drags[0][1][-1][1], 0.5 - 9.0 * PER_DB / HEIGHT, places=5)

    def test_two_points_are_dragged_one_after_the_other_and_not_in_a_batch(self):
        self.adapter.set_param(88, 6.0)
        self.set(89, -6.0)
        self.assertEqual([testid for testid, _ in self.desk.drags], ["handle-eq-band-1", "handle-eq-band-2"])
        self.assertEqual(self.desk.batches, [])

    def test_a_point_that_is_where_it_should_be_is_moved_away_and_dragged_back(self):
        # Left alone it would prove nothing of its handle.
        self.set(90, 0.0)
        self.assertEqual(len(self.desk.drags), 2)
        self.assertEqual(self.adapter.ledger.errors, [])
        self.assertAlmostEqual(self.desk.engine[90], 0.0, delta=0.12)

    def test_a_pixel_is_the_step_of_a_point(self):
        # 8.58 pixels a dB: a pixel is 0.12 dB, which 5.9 dB misses by less.
        self.set(91, 5.9)
        self.assertEqual(self.adapter.ledger.errors, [])
        self.desk.controls["handle-eq-band-4"]["drawn"] = -1.1 * PER_DB  # a plot drawn to another scale than it says
        self.set(91, -11.0)
        self.assertEqual(len(self.adapter.ledger.errors), 1)

    def test_a_point_that_does_not_say_its_scale_is_an_error(self):
        del self.desk.controls["handle-eq-band-5"]["unit"]
        self.set(92, 6.0)
        self.assertEqual(self.desk.drags, [])
        self.assertIn("does not say how far", self.adapter.ledger.errors[0])

    def test_internal_mode_drags_nothing(self):
        self.adapter.internal_mode = True
        self.set(88, 6.0)
        self.assertEqual(self.desk.drags, [])
        self.assertEqual([entry[1:] for entry in self.desk.log], [("set_param", 88, 6.0)])


BENDS = (279, 284, 295, 296)  # filter and mod envelope: decay and release, then the attack
PER_BEND = 30.0 * 72.0 / 83.0  # pixels for a bend of 1: 30 of the drawing's 83, which is 72 pixels high


class Bends(unittest.TestCase):
    def setUp(self):
        fixture = load_fixture()
        self.points = {number: fixture["ui_points"][number] for number in BENDS}
        self.desk = Desk({entry["testid"]: {"param": number, "kind": "point", "height": 6.0, "at_rest": 6.0, "unit": -PER_BEND, "home": entry["home"]}
                          for number, entry in self.points.items()}, {number: entry["home"] for number, entry in self.points.items()})
        self.adapter = TransportAdapter(self.desk.send, client=self.desk, fixture=fixture, read_layer=self.desk.read)
        self.adapter._ui_layer = 0

    def set(self, number, bend):
        self.adapter.set_param(number, bend)
        self.adapter.flush_ui()

    def test_the_home_key_of_a_bend_is_the_engines_default_and_its_ends_are_the_engines(self):
        for number, entry in self.points.items():
            self.assertEqual(entry["home"], engine_defaults()[number], number)
            self.assertEqual(tuple(entry["range"]), tuple(engine_ranges()[number]), number)

    def test_the_default_is_set_by_the_home_key_and_exactly(self):
        for number, entry in self.points.items():
            self.set(number, entry["home"])
            self.assertEqual(self.desk.engine[number], entry["home"])
            self.assertEqual(self.desk.keys[-1], (entry["testid"], "Home"))
        self.assertEqual(self.adapter.ledger.errors, [])
        # It stood there already: moved away first, or the key would prove nothing.
        self.assertEqual([testid for testid, _ in self.desk.drags], [entry["testid"] for entry in self.points.values()])

    def test_a_key_that_does_nothing_is_an_error_though_a_pixel_would_pass(self):
        control = self.desk.controls["handle-fenv-attack-curve"]
        control["home"] = 0.21
        self.set(295, self.points[295]["home"])
        self.assertEqual(len(self.adapter.ledger.errors), 1, self.adapter.ledger.errors)

    def test_any_other_bend_is_a_drag(self):
        self.set(295, -0.6)
        self.assertEqual(self.desk.keys, [])
        self.assertAlmostEqual(self.desk.engine[295], -0.6, delta=1.0 / PER_BEND)
        self.assertEqual(self.adapter.ledger.errors, [])


class Bars(unittest.TestCase):
    """The partials of the user's wavetable: 32 bars for the key frame whose button is on, four key frames."""
    HEIGHT = 140.0

    def setUp(self):
        self.defaults = {number: value for number, value in engine_defaults().items() if 700 <= number < 828}
        page = {f"handle-wavetable-harmonic-{n}": [{"param": 700 + 32 * key + n, "kind": "step", "height": self.HEIGHT, "tab": f"btn-wavetable-key-{key + 1}",
                                                    "home": self.defaults[700 + 32 * key + n]} for key in range(4)] for n in range(32)}
        self.desk = Desk(page, self.defaults)
        self.desk.tab = "btn-wavetable-key-1"
        self.adapter = TransportAdapter(self.desk.send, client=self.desk, fixture=load_fixture(), read_layer=self.desk.read)
        self.adapter._ui_layer = 0

    def set(self, values):
        for number, value in values.items():
            self.adapter.set_param(number, value)
        self.adapter.flush_ui()

    def test_each_partial_is_drawn_in_its_own_key_frame(self):
        want = {700: 0.8, 703: 0.25, 735: 0.4, 763: 0.6, 827: 0.3}
        self.set(want)
        self.assertEqual(self.adapter.ledger.errors, [])
        for number, value in self.defaults.items():
            self.assertAlmostEqual(self.desk.engine[number], want.get(number, value), delta=1.0 / self.HEIGHT if number in want else 0.0, msg=number)
        self.assertEqual(self.adapter.ledger.direct(), {})  # nothing went past the window

    def test_the_default_of_every_bar_is_its_home_key_and_exact(self):
        self.set({number: 0.5 if value != 0.5 else 0.7 for number, value in self.defaults.items()})
        self.set(self.defaults)
        self.assertEqual(self.desk.engine, self.defaults)
        self.assertEqual(self.adapter.ledger.errors, [])
        self.assertEqual({key for _testid, key in self.desk.keys}, {"Home"})

    def test_a_partial_turned_over_goes_past_its_bar_and_comes_back_by_it(self):
        """A bar stops at 0: -0.45 pressed on it became 0, and the suite heard another sound than it asked for."""
        self.set({702: -0.45})
        self.assertEqual(self.desk.engine[702], -0.45)
        self.assertEqual(list(self.adapter.ledger.direct()), [self.adapter.name_of(702)])
        self.set({702: 0.3})
        self.assertAlmostEqual(self.desk.engine[702], 0.3, delta=1.0 / self.HEIGHT)
        self.assertEqual(self.adapter.ledger.errors, [])

    def test_a_bar_that_sets_another_partial_is_an_error(self):
        self.desk.controls["handle-wavetable-harmonic-3"][1]["param"] = 736
        self.set({735: 0.4})
        self.assertEqual(len(self.adapter.ledger.errors), 1, self.adapter.ledger.errors)


if __name__ == "__main__":
    unittest.main()
