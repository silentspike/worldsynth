#!/usr/bin/env python3
"""The Python tests that need no engine, and proof that they ran.

  scripts/python-tests.py                    run them all
  scripts/python-tests.py --jobs 4           four side by side, each file in a
                                             process of its own
  scripts/python-tests.py --write-counts     and note how many each file has
  scripts/python-tests.py --without librosa  where a package cannot be had:
                                             the tests that need it are named
                                             as not run, the rest must pass

Until WP-508 no Python test ran anywhere by itself. Two had failed
unnoticed, one passed or failed by the load of the machine, and thirteen
scripts named `test_*.py` opened a connection to the engine when imported.

What ends this run with an error, besides a failed test:
  - a file named `test_*.py` that holds no test (a script under a test's name),
  - a skipped test (a test that did not run is not a test that passed),
  - a file with fewer tests than scripts/python-tests.counts says (something
    was not collected), or a file that list does not know,
  - a package missing that was not named with --without,
  - with --jobs, a file of which no process brought a result.
"""
import argparse
import concurrent.futures
import importlib.util
import multiprocessing
import os
import pathlib
import sys
import tempfile
import threading
import time

# One thread for the linear algebra under numpy, set before anything imports
# it: the library takes a thread for every core it sees, and on a busy runner
# they wait for each other far longer than they compute.
for _threads in ("OPENBLAS_NUM_THREADS", "OMP_NUM_THREADS", "MKL_NUM_THREADS"):
    os.environ.setdefault(_threads, "1")

import pytest  # noqa: E402

ROOT = pathlib.Path(__file__).resolve().parent.parent
# As `python -m pytest` in the root has it. A process of --jobs reads this line as well: without it the files below
# audio_ears/tests found their own package only if a file from the root had been there before them.
sys.path.insert(0, str(ROOT))

# Test files that are run by hand, and why.
BY_HAND = {
    "test_ui_engine_state.py": "needs the running UI and the engine",
    "test_ui_keyboard_expression.py": "needs the running UI and the engine",
    "test_ui_stereo_meter.py": "needs the running UI and the engine",
    "test_ui_alias_meter.py": "needs the running UI and the engine",
    "test_ui_voice_controls.py": "needs the running UI and the engine",
    "test_ui_number_fields.py": "needs the running UI and the engine",
    "test_ui_wavetable_bars.py": "needs the running UI and the engine",
    "test_ui_vocoder.py": "needs the running UI and the engine",
    "test_ui_mod_shapes.py": "needs the running UI and the engine",
    "test_ui_physical_color.py": "needs the running UI and the engine",
    "test_ui_formant.py": "needs the running UI and the engine",
    "test_ui_sample.py": "needs the running UI and the engine",
    "test_ui_eq_parametric.py": "needs the running UI and the engine",
    "test_ui_knob_steps.py": "needs the running UI and the engine",
    "test_ui_keyboard_fields.py": "needs the running UI and the engine",
    "test_ui_randomizer.py": "needs the running UI and the engine",
    "test_ui_osc_controls.py": "needs the running UI and the engine",
    "test_ui_fm.py": "needs the running UI and the engine",
    "test_ui_lfo.py": "needs the running UI and the engine",
    "test_ui_mod_routes.py": "needs the running UI and the engine",
    "test_ui_spectrum_frame.py": "needs the engine",
    "test_ui_full_state.py": "needs the running UI and the engine",
    "test_ui_a22.py": "needs the running UI and the engine",
    "test_ui_labels.py": "needs the running UI and the engine",
    "test_ui_keys.py": "needs the running UI and the engine",
    "test_ui_genome.py": "needs the running UI and the engine",
    "test_ui_output_limit.py": "needs the running UI and the engine",
    "test_ui_preset_search.py": "needs the running UI and the engine, with an empty preset folder",
    "test_ui_voice_drift.py": "needs the running UI and the engine",
    "test_ui_view_stays.py": "needs the running UI and the engine",
    "test_ui_fx_reload.py": "needs the running UI and the engine",
    "test_ui_fx_switch.py": "needs the running UI and the engine",
    "test_ui_typed_fields.py": "needs the running UI and the engine",
    "test_ui_engine_answers.py": "needs the running UI and the engine, in blocks of another length than 128",
}

# Tests that need a package an environment may lack (the CI has them all:
# requirements-test.txt). Named with --without, they are listed as not run.
NEEDS = {
    "librosa": (
        "test_scene_morph_switch.py::SquareNotSine::test_the_centroid_of_short_frames_wanders_on_a_steady_sine",
        "test_sub_osc_analyzer.py::SubOscAnalyzer::test_detuned_sub_is_not_accepted",
        "test_sub_osc_analyzer.py::SubOscAnalyzer::test_missing_sub_is_not_accepted",
        "test_sub_osc_analyzer.py::SubOscAnalyzer::test_silence_has_no_signal",
        "test_sub_osc_analyzer.py::SubOscAnalyzer::test_square_sub_below_a_saw_is_found_on_its_frequency",
        "test_sub_osc_analyzer.py::SubOscAnalyzer::test_sub_an_octave_too_high_is_not_accepted",
    ),
}

# How many tests each file has, one line a file: a run that collects fewer
# has lost tests. One line a file, and not one number for all, so that two
# branches that add tests do not both change the same line.
COUNTS = ROOT / "scripts" / "python-tests.counts"

STILL_RUNNING_S = 300

# Loaded once for all processes of --jobs: scipy.signal alone takes 1.7 s, and most files need it. Packages of others
# only, never one of ours: what a test changes in those must not be there for the next.
PRELOADED = ["pytest", "numpy", "scipy.signal"]


def read_counts() -> dict[str, int]:
    counts = {}
    for line in COUNTS.read_text().splitlines():
        if line.strip() and not line.startswith("#"):
            number, name = line.split(None, 1)
            counts[name.strip()] = int(number)
    return counts


class Tally:
    """Counts what was collected and what became of it."""

    def __init__(self):
        self.collected: dict[str, int] = {}
        self.passed = 0
        self.failed: list[str] = []
        self.skipped: list[str] = []

    def pytest_collection_finish(self, session):
        for item in session.items:
            name = item.nodeid.split("::")[0]
            self.collected[name] = self.collected.get(name, 0) + 1

    def pytest_runtest_logreport(self, report):
        if report.skipped:
            self.skipped.append(report.nodeid)
        elif report.failed:
            if report.nodeid not in self.failed:
                self.failed.append(report.nodeid)
        elif report.when == "call" and type(report) is pytest.TestReport:
            # Since pytest 9 every subtest sends a report of its own kind as
            # well: one that fails or is skipped counts above, one that passes
            # is part of its test and not a test more.
            self.passed += 1


def end_with_the_parent() -> None:
    """A process of --jobs does not go on computing when the one that started it was ended."""
    def wait():
        multiprocessing.parent_process().join()
        os._exit(1)
    threading.Thread(target=wait, daemon=True).start()


def run_file(command: list[str], name: str) -> tuple[str, int, Tally, float, str]:
    """One file in a process of --jobs: what came of it, and what it printed.

    Only the standard output is kept back, so that the files do not write
    into each other's lines. Where the threads of a test stand that still
    runs after five minutes goes to the error output, and is seen at once.
    """
    tally, start = Tally(), time.monotonic()
    sys.stdout.flush()
    with tempfile.TemporaryFile() as kept:
        before = os.dup(1)
        os.dup2(kept.fileno(), 1)
        try:
            code = int(pytest.main([*command, str(ROOT / name)], plugins=[tally]))
        finally:
            sys.stdout.flush()
            os.dup2(before, 1)
            os.close(before)
        kept.seek(0)
        text = kept.read().decode(errors="replace")
    return name, code, tally, time.monotonic() - start, text


def run_side_by_side(command: list[str], files: list[str], jobs: int, tally: Tally) -> tuple[int, list[str]]:
    """Every file in one of so many processes; pytest's code, and the files without a result."""
    code, left = 0, dict.fromkeys(files)
    # A process ends with its file: what one file left set in a module made another one red or green, by which of them
    # the process had taken before. Every one is forked from a server that has run no test and holds PRELOADED only.
    # Never 2 or more to save time: Python 3.13 and 3.14 start no new process while they still count a free one, so the
    # pool stands still once every process has had its share (4 processes, 40 tasks: with 2 it stopped after 8).
    context = multiprocessing.get_context("forkserver")
    context.set_forkserver_preload(PRELOADED)
    with concurrent.futures.ProcessPoolExecutor(jobs, mp_context=context,
                                                initializer=end_with_the_parent, max_tasks_per_child=1) as pool:
        for done in concurrent.futures.as_completed([pool.submit(run_file, command, name) for name in files]):
            try:
                name, its_code, its, seconds, text = done.result()
            except Exception as error:  # the process died, and with it all that was still to come
                print(f"python tests: a process ended without a result: {error!r}", flush=True)
                continue
            del left[name]
            good = its_code in (0, pytest.ExitCode.NO_TESTS_COLLECTED)  # a file without a test is named by main()
            if not good:
                code = max(code, its_code)
            print(f"{seconds:6.1f} s  {name}: {its.passed} passed" + ("" if good else f", pytest ended with {its_code}\n{text}"), flush=True)
            for test_file, number in its.collected.items():
                tally.collected[test_file] = tally.collected.get(test_file, 0) + number
            tally.passed += its.passed
            tally.failed += its.failed
            tally.skipped += its.skipped
    return code, list(left)


def test_files() -> list[str]:
    here = sorted(path.name for path in ROOT.glob("test_*.py") if path.name not in BY_HAND)
    below = sorted(str(path.relative_to(ROOT)) for path in (ROOT / "audio_ears" / "tests").glob("test_*.py"))
    # The preset pipeline's tools (#185-#189): no engine, no network.
    tools = sorted(str(path.relative_to(ROOT)) for path in (ROOT / "tools" / "presets").glob("test_*.py"))
    return here + below + tools


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--without", action="append", default=[], metavar="PACKAGE",
                        help="a package this environment does not have (its tests are named as not run)")
    parser.add_argument("--write-counts", action="store_true",
                        help="write the number of tests of each file to scripts/python-tests.counts")
    parser.add_argument("--jobs", type=int, default=1, metavar="N",
                        help="run the files in N processes side by side (default: 1, all in this one)")
    parser.add_argument("pytest_args", nargs="*", help="passed on to pytest (after --)")
    args = parser.parse_args()

    unknown = [name for name in args.without if name not in NEEDS]
    if unknown:
        print(f"python tests: --without {', '.join(unknown)}: no test is known to need it (known: {', '.join(NEEDS)})")
        return 2
    there = {name: importlib.util.find_spec(name) is not None for name in NEEDS}
    unexpected = [name for name, found in there.items() if not found and name not in args.without]
    if unexpected:
        print(f"python tests: {', '.join(unexpected)} is not installed. Install it, or name it with --without "
              f"to run without the tests that need it.")
        return 2
    here_after_all = [name for name in args.without if there[name]]
    if here_after_all:
        print(f"python tests: --without {', '.join(here_after_all)}, but it is installed: its tests can run. "
              f"Take the option away.")
        return 2

    not_run = [test for name in args.without for test in NEEDS[name]]
    files = test_files()
    tally = Tally()
    # A test still running after five minutes prints where every thread stands,
    # with its own name, and goes on: whoever reads the log of a job that hit
    # its limit then knows which test it was.
    command = ["-q", "-p", "no:cacheprovider", "-o", f"faulthandler_timeout={STILL_RUNNING_S}", "--rootdir", str(ROOT), *args.pytest_args]
    command += [f"--deselect={test}" for test in not_run]
    problems = []
    if args.jobs > 1:
        code, without_result = run_side_by_side(command, files, args.jobs, tally)
        if without_result:
            problems.append("no result of: " + ", ".join(without_result))
    else:
        code = pytest.main(command + [str(ROOT / name) for name in files], plugins=[tally])

    if code != 0:
        problems.append(f"pytest ended with {int(code)}")
    empty = [name for name in files
             if tally.collected.get(name, 0) == 0 and not any(test.startswith(name + "::") for test in not_run)]
    if empty:
        problems.append("no test in: " + ", ".join(empty) + " (a script under a test's name? it belongs to tools/)")
    if tally.skipped:
        problems.append(f"{len(tally.skipped)} skipped: " + ", ".join(tally.skipped[:5]))
    # What a file has: what was collected of it and what was left out by name.
    has = {name: tally.collected.get(name, 0) + sum(1 for test in not_run if test.startswith(name + "::")) for name in files}
    if args.write_counts:
        if args.pytest_args:
            print("python tests: --write-counts counts every test; not with arguments for pytest")
            return 2
        COUNTS.write_text("# Tests in each file (scripts/python-tests.py --write-counts).\n"
                          + "".join(f"{has[name]:4d} {name}\n" for name in files))
    expected = read_counts()
    unknown_files = [name for name in files if name not in expected]
    if unknown_files:
        problems.append("not in scripts/python-tests.counts: " + ", ".join(unknown_files) + " (run with --write-counts)")
    if not args.pytest_args:
        fewer = [f"{name} ({has[name]} of {expected[name]})" for name in files if name in expected and has[name] < expected[name]]
        if fewer:
            problems.append("fewer tests than counted: " + ", ".join(fewer))
        gone = [name for name in expected if name not in files]
        if gone:
            problems.append("counted, but not there: " + ", ".join(gone))

    ran = sum(1 for name in files if tally.collected.get(name, 0))
    print(f"\npython tests: {tally.passed} passed, {len(tally.failed)} failed, {len(tally.skipped)} skipped "
          f"in {ran} files" + (f" ({len(files) - ran} more with all of their tests not run)" if ran < len(files) else ""))
    for name in args.without:
        print(f"  NOT RUN, {name} is not installed ({len(NEEDS[name])}):")
        for test in NEEDS[name]:
            print(f"    {test}")
    for name, why in BY_HAND.items():
        print(f"  by hand: {name} ({why})")
    for problem in problems:
        print(f"  ERROR: {problem}")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
