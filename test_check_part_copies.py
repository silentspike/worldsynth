#!/usr/bin/env python3
"""The check that no part is read by value (scripts/check-part-copies.py)."""
import importlib.util
import pathlib
import unittest

spec = importlib.util.spec_from_file_location("check", pathlib.Path(__file__).parent / "scripts" / "check-part-copies.py")
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class PartCopies(unittest.TestCase):
    def test_a_field_read_through_the_array_is_found(self):
        for line in ("    const x = self.parts[0].part_block.master_vol;",
                     "    try std.testing.expect(eng.parts[1].arp.holds(60));",
                     "    if (r.eng.parts[p].fx_made) return;"):
            self.assertEqual(len(check.offences(line)), 1, line)

    def test_a_pointer_or_part_at_is_not(self):
        for line in ("    const part = &self.parts[0];",
                     "    const first = &self.parts[0].part_block;",
                     "    for (&self.parts, 0..) |*part, p| {",
                     "    eng.part_at(0).arp.holds(60);",
                     "    // self.parts[0].field in a comment",
                     "    return &self.parts[index];"):
            self.assertEqual(check.offences(line), [], line)

    def test_the_source_has_none(self):
        self.assertEqual(check.main(), 0)


if __name__ == "__main__":
    unittest.main()
