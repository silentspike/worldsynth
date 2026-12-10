"""A native picture is the test's own window's (#538): each UI window has
its control port, and a picture names the engine of the window that took it."""
import os
import unittest
from unittest import mock

import ui_test


class UiCtlPort(unittest.TestCase):
    def test_the_port_comes_from_the_environment_else_9099(self):
        with mock.patch.dict(os.environ, {"WORLDSYNTH_UI_CTL_PORT": "9199"}):
            self.assertEqual(9199, ui_test.ui_ctl_port())
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("WORLDSYNTH_UI_CTL_PORT", None)
            self.assertEqual(9099, ui_test.ui_ctl_port())
        with mock.patch.dict(os.environ, {"WORLDSYNTH_UI_CTL_PORT": "nonsense"}):
            self.assertEqual(9099, ui_test.ui_ctl_port())

    def test_a_picture_from_the_window_at_another_engine_is_refused(self):
        self.assertIn("ws://127.0.0.1:9290", ui_test.picture_of_another_engine("ws://127.0.0.1:9290", 9190))
        self.assertEqual("", ui_test.picture_of_another_engine("ws://127.0.0.1:9190", 9190))
        self.assertEqual("", ui_test.picture_of_another_engine("ws://127.0.0.1:9190/", 9190))
        # A window of an older build names no engine: nothing to compare with.
        self.assertEqual("", ui_test.picture_of_another_engine(None, 9190))
        self.assertEqual("", ui_test.picture_of_another_engine("", 9190))


if __name__ == "__main__":
    unittest.main()
