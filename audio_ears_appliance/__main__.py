"""`python3 -m audio_ears_appliance`: the measuring chain started on the appliance itself.

The appliance runs the one core of `audio_ears` (#514). This package was
a second copy of it, and the copies had come apart: gate E wanted 8 on
one and 9 on the other (#508), `taste` started different suites (#513),
the appliance's UR22 scoring had no health check of the loopback, and a
fix had to be made twice. What is different on the appliance (the
recordings are files here, nothing goes over ssh) is asked in
`audio_ears.core.site`.

A run started here measures the internal path and the UR22 by default,
as it always did: the UI path only with `--via-ui` (or `--path`).
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))


def appliance_argv(argv: list[str]) -> list[str]:
    """The arguments of a run on the appliance: without the UI path unless one is asked for."""
    asked = any(a == flag or a.startswith(flag + "=") for a in argv for flag in ("--via-ui", "--path", "--no-ui"))
    return argv if asked else [*argv, "--no-ui"]


def main() -> None:
    from audio_ears.__main__ import main as run
    sys.argv = [sys.argv[0], *appliance_argv(sys.argv[1:])]
    run()


if __name__ == "__main__":
    main()
