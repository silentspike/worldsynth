#!/usr/bin/env python3
"""The points of the EQ are dragged in the UI, from where they stand to where they are set.

Run: python3 -m unittest test_ui_points -v
"""
import unittest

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


if __name__ == "__main__":
    unittest.main()
