#!/usr/bin/env python3
"""A suite that runs on the appliance itself finds the UR22 session where the readers look.

Run: python3 -m unittest test_ur22_local_links
"""
import importlib
import tempfile
import unittest
from pathlib import Path

from audio_ears.core import ur22_session


class LocalSessionLinks(unittest.TestCase):
    def check(self, module_name):
        ur22 = importlib.import_module(module_name)
        with tempfile.TemporaryDirectory() as work:
            session_dir = Path(work) / "session"
            session_dir.mkdir()
            saved = (ur22.UR22_REMOTE_PATH, ur22.UR22_LOCAL_SESSION, ur22.UR22_LOCAL_START_STAMP)
            ur22.UR22_REMOTE_PATH = str(session_dir / "ears_ur22_session.raw")
            ur22.UR22_LOCAL_SESSION = Path(work) / "wav" / "_ur22_session.raw"
            ur22.UR22_LOCAL_START_STAMP = Path(work) / "wav" / "_ur22_session.raw.start"
            try:
                ur22._link_local_session()
                local_clock = Path(ur22_session.clock_path(str(ur22.UR22_LOCAL_SESSION)))
                # Before the recorder has written anything the names lead nowhere, and say so.
                self.assertFalse(ur22.UR22_LOCAL_SESSION.exists())
                # What the recorder writes afterwards is what the readers get.
                Path(ur22.UR22_REMOTE_PATH).write_bytes(b"\x01\x02\x03")
                Path(ur22.UR22_REMOTE_PATH + ".start").write_text("1795000000.5\n")
                Path(ur22_session.clock_path(ur22.UR22_REMOTE_PATH)).write_text("0 1795000000.5\n")
                self.assertEqual(ur22.UR22_LOCAL_SESSION.read_bytes(), b"\x01\x02\x03")
                self.assertTrue(ur22.UR22_LOCAL_SESSION.is_file())
                self.assertEqual(ur22.UR22_LOCAL_START_STAMP.read_text().strip(), "1795000000.5")
                self.assertEqual(local_clock.read_text(), "0 1795000000.5\n")
                # A second session replaces the links of the first (also when its files are gone).
                Path(ur22.UR22_REMOTE_PATH).unlink()
                ur22._link_local_session()
                self.assertFalse(ur22.UR22_LOCAL_SESSION.exists())
                Path(ur22.UR22_REMOTE_PATH).write_bytes(b"\x09")
                self.assertEqual(ur22.UR22_LOCAL_SESSION.read_bytes(), b"\x09")
            finally:
                ur22.UR22_REMOTE_PATH, ur22.UR22_LOCAL_SESSION, ur22.UR22_LOCAL_START_STAMP = saved

    def test_laptop_package(self):
        self.check("audio_ears.core.ur22")


if __name__ == "__main__":
    unittest.main()
