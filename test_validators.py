#!/usr/bin/env python3
import tempfile
import unittest
from pathlib import Path

from audio_ears.suites.validators import detect_supported_plugin_formats, discover_plugin_artifact


class ValidatorDiscoveryTests(unittest.TestCase):
    def test_detect_supported_plugin_formats_finds_clap_from_build_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            root = Path(tmpdir)
            (root / "build.zig").write_text(
                'const plugin = "worldsynth.clap";\nconst step = "Build CLAP plugin (.clap)";\n'
            )
            self.assertEqual(detect_supported_plugin_formats(build_file=str(root / "build.zig")), ["clap"])

    def test_discover_plugin_artifact_finds_zig_out_library(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            root = Path(tmpdir)
            artifact = root / "zig-out" / "lib" / "worldsynth.clap"
            artifact.parent.mkdir(parents=True)
            artifact.write_text("dummy")
            self.assertEqual(discover_plugin_artifact("clap", root=str(root)), str(artifact))


if __name__ == "__main__":
    unittest.main()
