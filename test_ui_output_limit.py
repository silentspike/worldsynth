#!/usr/bin/env python3
"""LIMITER in the standalone: the output stage is always in, so the button is lit and takes no press (parameter 271).

End-to-end: needs the standalone engine and one UI window with the test harness
(WORLDSYNTH_WS_HOST). In a plugin the button switches the stage:
scripts/clap-gui-probe.py looks at that.

Run: WORLDSYNTH_WS_HOST=127.0.0.1 python3 -m unittest test_ui_output_limit -v
"""
import time
import unittest

from audio_ears.core.ws import engine_param_values
from ui_test import UITestClient

OUTPUT_STAGE, BUTTON = 271, "btn-output-limit"


class OutputLimit(unittest.TestCase):
    def test_the_standalone_shows_it_on_and_takes_no_press(self):
        client = UITestClient()
        self.addCleanup(client.close)
        before = engine_param_values([OUTPUT_STAGE])
        button = client.control_state([BUTTON])[BUTTON]
        self.assertTrue(button["on"] and button["disabled"], button)
        client.click(testid=BUTTON)
        time.sleep(0.4)
        self.assertEqual(engine_param_values([OUTPUT_STAGE]), before)
        self.assertTrue(client.control_state([BUTTON])[BUTTON]["on"])


if __name__ == "__main__":
    unittest.main()
