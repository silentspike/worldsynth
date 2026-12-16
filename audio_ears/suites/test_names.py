"""The tests a run was asked for by name, known before anything is recorded.

A name that was no test used to end in a warning and a run of everything:
`--suite wheels --test 1-Sustain` took all 156 recordings of the
oscillators, because the oscillators answered an unknown name with every
recording they have, and `wheels` was never asked (#497, 2026-12-02). Now a
run whose names are not all tests of its suite does not start.
"""
import difflib
import importlib
import inspect

from .table import OWN_SINGLE_TEST, SUITE_RUNNERS, runner_of


# The suites whose tests stand in a registry of groups and recordings.
REGISTRIES = {"filters": "test_registry", "oscillators": "osc_test_registry", "advanced_engines": "advanced_test_registry"}


class UnknownTest(ValueError):
    """A name that is no test of the suite asked; the message names those there are."""


def split_names(text: str) -> list[str]:
    """`a, b` as [a, b]. A list that names nothing is refused: an empty variable in a script would run everything."""
    names = [name.strip() for name in text.split(",")]
    names = [name for name in names if name]
    if not names:
        raise UnknownTest("no test named")
    return names


def _refuse(where: str, unknown: list[str], there_are: list[str]) -> UnknownTest:
    lines = [f"no such test in {where}: {', '.join(unknown)}"]
    folded = {name.lower(): name for name in there_are}
    near = [folded[n] for u in unknown for n in difflib.get_close_matches(u.lower(), list(folded), n=2)]
    if near:
        lines.append(f"close to it: {', '.join(dict.fromkeys(near))}")
    lines.append(f"there are: {', '.join(there_are)}")
    return UnknownTest("\n  ".join(lines))


def _recordings(suite: str, names: list[str]) -> tuple[set[str], list[str], list[str]]:
    """What `names` mean in a suite with a registry: recordings, names unknown there, the groups there are."""
    registry = importlib.import_module(f"audio_ears.suites.{REGISTRIES[suite]}")
    AGGREGATES, RECORDINGS = registry.AGGREGATES, registry.RECORDINGS
    found: set[str] = set()
    unknown = []
    for name in names:
        if name in AGGREGATES:
            found.update(AGGREGATES[name].recordings)
        elif name in RECORDINGS:
            found.add(name)
        elif suite == "filters":
            # A part of a group's name ("Dispatch"): the first group that has it.
            group = next((g for g in AGGREGATES if name.lower() in g.lower()), None)
            found.update(AGGREGATES[group].recordings if group else ())
            if group is None:
                unknown.append(name)
        else:
            # A part of a recording's name: every recording that has it.
            part = {r for r in RECORDINGS if name in r}
            found |= part
            if not part:
                unknown.append(name)
    return found, unknown, list(AGGREGATES)


def is_test(name: str) -> bool:
    """Whether `--test` knows `name` as it stands, a group or a recording: no part of one, no list."""
    for suite in OWN_SINGLE_TEST:
        registry = importlib.import_module(f"audio_ears.suites.{REGISTRIES[suite]}")
        if name in registry.AGGREGATES or name in registry.RECORDINGS:
            return True
    return False


def recordings_of(suite: str, names) -> set[str]:
    """The recordings of a suite with a registry that `names` (groups, recordings, parts of them) mean."""
    found, unknown, groups = _recordings(suite, sorted(names))
    if unknown:
        raise _refuse(suite, unknown, groups)
    return found


def single_test_run(suite: str | None, text: str) -> tuple[str, set[str]]:
    """The suite (`filters` or `oscillators`) and the recordings of a `--test` run.

    With neither named, the suite is the one that knows every name, the
    filters first. Names of both are refused: one run records one of them.
    """
    names = split_names(text)
    if suite in OWN_SINGLE_TEST:
        return suite, recordings_of(suite, names)
    if suite is not None:
        raise UnknownTest(f"{suite} cannot run a single test, only as a whole")
    known = {}
    for own in OWN_SINGLE_TEST:
        found, unknown, _ = _recordings(own, names)
        if not unknown:
            return own, found
        known[own] = set(names) - set(unknown)
    nowhere = [name for name in names if not any(name in of for of in known.values())]
    if nowhere:
        raise _refuse("filters and oscillators", nowhere, [g for own in OWN_SINGLE_TEST for g in _recordings(own, [])[2]])
    raise UnknownTest(f"tests of filters and of oscillators in one run, name them apart: {', '.join(names)}")


def tests_of(suite: str) -> list[str]:
    """The tests of a suite without a registry: its CHECKS, or the keys of its RECORDINGS (the recordings each test needs)."""
    module = importlib.import_module(f"audio_ears.{SUITE_RUNNERS[suite][0]}")
    if hasattr(module, "CHECKS"):
        return [check.name for check in module.CHECKS]
    return list(module.RECORDINGS)


def check_groups(suites: list[str], text: str) -> set[str]:
    """The tests a `--groups` run of one suite keeps; refused unless that suite has every one of them."""
    names = split_names(text)
    if len(suites) != 1:
        raise UnknownTest(f"single tests need one suite, not {len(suites)}")
    suite = suites[0]
    if suite in REGISTRIES:
        recordings_of(suite, names)
        return set(names)
    if "test_filter" not in inspect.signature(runner_of(suite)).parameters:
        raise UnknownTest(f"{suite} cannot run a single test, only as a whole")
    there_are = tests_of(suite)
    unknown = [name for name in names if name not in there_are]
    if unknown:
        raise _refuse(suite, unknown, there_are)
    return set(names)


def listing(suite: str) -> str:
    """Every test of a suite, as `--list-tests` prints it: in groups with their recordings where it has a registry."""
    if suite not in REGISTRIES:
        module = importlib.import_module(f"audio_ears.{SUITE_RUNNERS[suite][0]}")
        if not (hasattr(module, "CHECKS") or hasattr(module, "RECORDINGS")):
            return f"  {suite}: runs as a whole, without tests of their own name"
        names = tests_of(suite)
        return "\n".join([f"  {suite}: {len(names)} tests", *(f"    {name}" for name in names)])
    registry = importlib.import_module(f"audio_ears.suites.{REGISTRIES[suite]}")
    recordings, groups = registry.RECORDINGS, registry.AGGREGATES
    baselines = {name for name, spec in recordings.items() if getattr(spec, "role", "test") == "baseline"}
    lines = [f"  {suite}: {len(recordings)} recordings in {len(groups)} groups, {len(recordings) - len(baselines)} tests"
             + (f" and {len(baselines)} baselines they are compared with" if baselines else "")]

    def said(name: str) -> str:
        return f"    {name} (~{recordings[name].expected_dur_s:.0f}s{', baseline' if name in baselines else ''})"

    for name, group in groups.items():
        lines += [f"  {name} [{len(group.recordings)} recordings, gate={group.gate}]", *map(said, group.recordings)]
    alone = [name for name in recordings if not any(name in group.recordings for group in groups.values())]
    if alone:
        lines += ["  in no group", *map(said, alone)]
    seconds = sum(spec.expected_dur_s for spec in recordings.values())
    return "\n".join([*lines, f"  Total: ~{seconds:.0f}s ({seconds / 60:.0f}min)"])
