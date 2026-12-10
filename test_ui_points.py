#!/usr/bin/env python3
"""The points of the EQ are dragged in the UI, from where they stand to where they are set.

Run: python3 -m unittest test_ui_points -v
"""
import json
import unittest

from audio_ears.core.fixtures import load_fixture
from audio_ears.core.transport import TransportAdapter

PER_DB = 148.0 / (24.0 * 12.0)  # heights of the point for one dB


class FakeClient:
    def __init__(self):
        self.drags = []
        self.batches = []
        self.clicks = []

    def click(self, *, testid=None):
        # The adapter shows the layer of a parameter first (its tab, WP-499).
        self.clicks.append(testid)
        return {"ok": True}

    def draw(self, points, *, testid=None):
        self.drags.append((testid, points))
        return {"ok": True}

    def run_batch(self, commands, timeout=20.0):
        self.batches.append(commands)
        return {"ok": True, "errors": []}


class Points(unittest.TestCase):
    def setUp(self):
        self.sent = []
        self.client = FakeClient()
        self.adapter = TransportAdapter(self.sent.append, client=self.client, fixture=load_fixture())
        self.adapter.internal_mode = False

    def raw(self):
        return [(m["id"], m["val"]) for m in map(json.loads, self.sent) if m.get("cmd") == "set_param"]

    def test_a_gain_is_a_drag_from_where_the_point_stands(self):
        self.adapter.set_param(92, 12.0)
        self.adapter.flush_ui()
        self.adapter.set_param(92, -12.0)
        self.adapter.flush_ui()
        (first_id, first), (second_id, second) = self.client.drags
        self.assertEqual(first_id, "handle-eq-band-5")
        self.assertEqual(first[0], [0.5, 0.5])
        self.assertAlmostEqual(first[-1][1], 0.5 - 12.0 * PER_DB, places=5)   # up
        self.assertAlmostEqual(second[-1][1], 0.5 + 24.0 * PER_DB, places=5)  # down, from +12
        # The engine gets the value directly as well, before and after the UI.
        self.assertEqual(self.raw().count((92, 12.0)), 2)

    def test_many_values_before_a_flush_are_one_drag_to_the_last(self):
        for gain in (3.0, 6.0, 9.0):
            self.adapter.set_param(88, gain)
        self.adapter.flush_ui()
        self.assertEqual(len(self.client.drags), 1)
        self.assertAlmostEqual(self.client.drags[0][1][-1][1], 0.5 - 9.0 * PER_DB, places=5)

    def test_two_points_are_dragged_one_after_the_other_and_not_in_a_batch(self):
        self.adapter.set_param(88, 6.0)
        self.adapter.set_param(89, -6.0)
        self.adapter.flush_ui()
        self.assertEqual([testid for testid, _ in self.client.drags], ["handle-eq-band-1", "handle-eq-band-2"])
        self.assertEqual(self.client.batches, [])

    def test_a_point_that_is_where_it_should_be_is_not_touched(self):
        self.adapter.set_param(90, 0.0)
        self.adapter.flush_ui()
        self.adapter.set_param(90, 0.1)   # within the snap of the UI: still 0
        self.adapter.flush_ui()
        self.assertEqual(self.client.drags, [])

    def test_after_a_reset_every_point_is_at_rest_again(self):
        self.adapter.set_param(95, 12.0)
        self.adapter.flush_ui()
        self.adapter._point_values.clear()  # what reset() does once the engine is reset
        self.adapter.set_param(95, 12.0)
        self.adapter.flush_ui()
        self.assertEqual(len(self.client.drags), 2)
        self.assertAlmostEqual(self.client.drags[1][1][-1][1], 0.5 - 12.0 * PER_DB, places=5)

    def test_internal_mode_drags_nothing(self):
        self.adapter.internal_mode = True
        self.adapter.set_param(88, 6.0)
        self.adapter.flush_ui()
        self.assertEqual(self.client.drags, [])
        self.assertEqual(self.raw(), [(88, 6.0)])


if __name__ == "__main__":
    unittest.main()
