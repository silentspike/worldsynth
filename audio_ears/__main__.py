"""audio_ears v2 CLI — 6-Gate Release Architecture for WorldSynth.

3-Tier test levels:
  --tier dev      Fast technical checks (Gate B+C), run often
  --tier premium  Musical quality + analog (Gate C+D+E), pre-release
  --tier release  Full abnahme (Gate A-F), release candidate only

Legacy mode (backward compat):
  --suite filters  Runs filters_v2 suite (maps to dev tier)
"""
import argparse
import importlib
import inspect
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent.parent))


def _suite_names() -> list[str]:
    from audio_ears.suites.table import SUITE_RUNNERS
    return list(SUITE_RUNNERS)


# The run ends with this when the machine did not run during recordings, however often they were repeated, and nothing
# that was measured failed: neither passed nor failed.
NOT_MEASURED = 76


def _open_code(results, ledger, gates=()) -> int | None:
    """What a run ends with in which not everything was measured, or a late window is not judged yet: 1 when something
    that was measured has failed, however much else was not, else NOT_MEASURED. None when nothing is open."""
    if not (ledger.unmeasured or ledger.unjudged):
        return None
    from .core.transport import is_red


    def failed(test) -> bool:
        return isinstance(test, dict) and ledger.why_unmeasured(test) is None and is_red(test)

    # A gate that is shut for no test of its own (nothing was run for it) is shut for what was measured.
    shut = any(not gate.passed and not gate.undecided and (not gate.tests or any(failed(test) for test in gate.tests))
               for gate in gates)
    return 1 if ledger.errors or shut or any(failed(test) for test in results) else NOT_MEASURED


def _judged_on(module) -> dict[str, list[str]]:
    """test → the recordings it is judged on. A suite says it apart from `get_result_recording_map` where that has only
    the tests judged on the loopback as well."""
    none = lambda: {}  # noqa: E731
    return getattr(module, "get_result_recording_map", none)() | getattr(module, "get_judged_recordings", none)()


def _takes_of(suite: str):
    """For `run_until_valid`: what each test of a suite is judged on, as the suite says once it has run."""
    def takes():
        from .core.capture import get_run_id, set_run_id
        module = importlib.import_module(f".suites.{suite}", package="audio_ears")
        return _judged_on(module), get_run_id, set_run_id
    return takes


def _suites_of(args) -> list[str]:
    """The suites `--suite` or `--tier` mean; none when neither is given."""
    if args.suite:
        from audio_ears.suites.table import ALL_SUITES
        return list(ALL_SUITES) if args.suite == "all" else [args.suite]
    return {
        "dev": ["filters"],
        "premium": ["filters", "mix_context", "regression"],
        "release": ["filters", "mix_context", "regression", "stress"],
    }.get(args.tier, [])


def main():
    # `--overview FILE...`: every test below its target over the summaries
    # named, worst first, with what was measured. Needs no engine.
    if len(sys.argv) > 2 and sys.argv[1] == "--overview":
        from .core.overview import overview, render
        suites, rows = overview(sys.argv[2:])
        print(render(suites, rows))
        sys.exit(1 if rows else 0)
    parser = argparse.ArgumentParser(description="audio_ears v2 — 6-Gate Release Architecture")

    # New 3-tier interface
    parser.add_argument("--tier", choices=["dev", "premium", "release"],
                        help="Test tier: dev (fast), premium (musical), release (full abnahme)")

    # Legacy suite interface (backward compat)
    parser.add_argument("--suite", choices=[*_suite_names(), "all"], help="Test suite to run (see audio_ears/suites/table.py)")

    parser.add_argument("--test", metavar="NAME", help="Run test(s) (e.g. comb_pitch, 1-Dispatch, dispatch_SVF,slope_SVF)")
    parser.add_argument("--path", choices=["all", "internal", "ur22", "ui"], default="all",
                        help="Audio path(s) to test: all (default), internal, ur22, ui")
    parser.add_argument("--list-tests", action="store_true", help="List all 134 atomic tests")
    parser.add_argument("--groups", metavar="GROUPS", help="Comma-separated group IDs to filter (e.g. O17-Noise,O18-SubOsc)")
    parser.add_argument("--new-baselines", action="store_true",
                        help="Keep the recordings of taste, golden and regression as their new baselines, with the "
                             "engine's commit and the day (the engine alone: --path internal). Without it no run writes one")
    parser.add_argument("--via-ui", action="store_true", help="Route notes through UI TestHarness")
    parser.add_argument("--no-ui", action="store_true", help="Skip UI path even when UI is available")
    parser.add_argument("--profile", choices=[
        "smoke_quick", "dev_filters_only", "dev_full",
        "review_multi_path", "release_full",
    ], help="Run profile from golden_patch_run_profiles.yaml (v3)")
    parser.add_argument("--validate-report", metavar="PATH",
                        help="Validate a JSON report for consistency (v3)")
    parser.add_argument("--validate-vst3", metavar="PATH", help="Run pluginval on VST3 plugin")
    parser.add_argument("--validate-clap", metavar="PATH", help="Run clap-validator on CLAP plugin")
    parser.add_argument("--rt-lint", metavar="DIR", default=None, help="Run RT lint on source directory")
    args = parser.parse_args()
    # `--suite delay --test 1-EchoTime`: the suite again with that test alone.
    from audio_ears.suites.table import one_test_of_a_suite
    if one_test_of_a_suite(args.suite, args.test):
        args.groups, args.test = args.test, None
    # A name that is no test ends the run here, with 2 and the names there
    # are, before the engine is touched (audio_ears/suites/test_names.py).
    from audio_ears.suites.test_names import UnknownTest, check_groups, single_test_run
    single = groups_filter = None
    try:
        if args.test is not None:
            single = single_test_run(args.suite, args.test)
        if args.groups is not None:
            groups_filter = check_groups(_suites_of(args), args.groups)
    except UnknownTest as e:
        print(f"  {e}", file=sys.stderr)
        sys.exit(2)

    # ── v3: Profile mode ──
    if args.profile:
        import pathlib as _pathlib
        data_dir = _pathlib.Path(__file__).parent / "data"
        from .core.catalog import load_all, CatalogError
        try:
            ctx = load_all(
                catalog_path=data_dir / "tests_catalog.yaml",
                metrics_path=data_dir / "metrics_catalog.yaml",
                pack_path=data_dir / "golden_patch_pack.yaml",
                baseline_path=data_dir / "baseline_registry.yaml",
                manifest_path=data_dir / "golden_patch_manifest.yaml",
                profiles_path=data_dir / "golden_patch_run_profiles.yaml",
                listening_path=data_dir / "listening_manifest.yaml",
                cal_internal_path=data_dir / "calibration_internal.yaml",
                cal_ui_path=data_dir / "calibration_ui.yaml",
                cal_ur22_path=data_dir / "calibration_ur22.yaml",
                profile_id=args.profile,
            )
            print(f"\n{'='*60}")
            print(f"  QA System v3 — Profile: {ctx.profile.id}")
            print(f"  Tier: {ctx.profile.tier} | Mode: {ctx.profile.evaluation_mode.value}")
            print(f"  Tests: {len(ctx.test_defs)} | Patches: {len(ctx.execution_plan['patches'])}")
            print(f"  Suites: {ctx.profile.execute_suites}")
            print(f"  Paths: {list(k for k,v in ctx.profile.execute_paths.items() if v)}")
            print(f"  Gates: {ctx.profile.required_gates}")
            print(f"{'='*60}\n")
            print("Profile loaded successfully. Full execution requires Phase 3 integration.")
            print("Use --tier dev for legacy suite execution.")
        except CatalogError as e:
            print(f"CATALOG ERROR: {e}", file=sys.stderr)
            sys.exit(1)
        sys.exit(0)

    # ── v3: Report validation ──
    if args.validate_report:
        print(f"Report validation not yet implemented (Phase 3.5)")
        sys.exit(0)

    # ── Single test mode ──
    if args.list_tests:
        from .suites.test_registry import list_tests
        list_tests()
        sys.exit(0)

    if single:
        # Single test mode: supports atomic names AND group names
        # e.g. --test "comb_pitch" or --test "10-CombPitch" or --test "dispatch_SVF,slope_Ladder"
        single_suite, test_filter = single
        from .core.fixtures import load_fixture
        from .core.calibrate import calibrate_session
        from .core.ws import ws_connect, ws_send_text
        from .core.ur22 import ur22_capture_start, ur22_capture_stop, cleanup_ur22_session

        print(f"\n{'='*60}")
        print(f"  FILTERED RUN: {', '.join(sorted(test_filter))}")
        print(f"{'='*60}")

        try:
            ws = ws_connect()
        except Exception as e:
            print(f"\n  FAIL-FAST: Engine not reachable — {e}")
            print(f"  Cannot run tests without engine connection. Aborting.")
            sys.exit(1)
        ws_send_fn = lambda text: ws_send_text(ws, text)
        # Determine which paths to run
        path_mode = getattr(args, 'path', 'all') or 'all'
        run_ui = path_mode in ("all", "ui")
        run_ur22 = path_mode in ("all", "ur22")
        run_internal = path_mode in ("all", "internal")

        client = None
        if run_ui:
            try:
                from ui_test import UITestClient
                client = UITestClient()
                print("  UI Client: OK")
            except Exception as e:
                print(f"  UI Client: NOT AVAILABLE ({e})")
        else:
            print(f"  UI Client: SKIPPED (--path {path_mode})")

        ur22_active = False
        if run_ur22:
            try:
                ur22_capture_start(single_suite)
                ur22_active = True
                print("  UR22: ACTIVE")
            except Exception as e:
                print(f"  UR22: FAILED ({e})")
                tier = getattr(args, 'tier', 'dev') or 'dev'
                if tier == "release":
                    print(f"  FAIL-FAST: UR22 required for release tier. Aborting.")
                    sys.exit(1)
        else:
            print(f"  UR22: SKIPPED (--path {path_mode})")

        try:
            fixture = load_fixture("worldsynth")
            from .core.transport import TransportAdapter, run_until_valid
            adapter = TransportAdapter(ws_send=ws_send_fn, client=client, fixture=fixture)
            adapter.build_param_map()

            from .suites.worldsynth_marker import WorldSynthMarker
            marker = WorldSynthMarker(client=client, fixture=fixture, ws_send=ws_send_fn)

            # Calibration: use cached if valid, else run fresh (even for single tests)
            cal_cache = Path("quality_results/wav/calibration.json")
            cal_valid = False
            if cal_cache.exists():
                import json as _json
                with open(cal_cache) as _f:
                    cal = _json.load(_f)
                # Valid = has real UR22 data (not -200dB defaults)
                cal_valid = cal.get("ur22_noise_floor_db", -200) > -150
                if cal_valid:
                    cal["skipped"] = False
                    print(f"  [CAL] Using cached calibration ({cal.get('timestamp', '?')})")
            if not cal_valid:
                print("  [CAL] Running fresh calibration...")
                cal = calibrate_session(adapter, marker)

            # use_ui=True triggers Phase 1b (separate UI capture run)
            # Active when: --via-ui flag OR --path ui
            do_ui = args.via_ui or (path_mode in ("all", "ui"))  # WP-185: --path all must include UI
            adapter.ui_asked = do_ui and client is not None
            adapter.ledger.suite = single_suite

            if single_suite == "oscillators":
                from .suites.oscillators import run_oscillator_suite
                try:
                    results = run_until_valid(adapter, lambda: run_oscillator_suite(
                        adapter, cal, use_ui=(do_ui and client is not None), test_filter=test_filter), _takes_of("oscillators"))
                except RuntimeError as e:
                    if "preflight" in str(e).lower():
                        print(f"\n  ABORT: {e}")
                        sys.exit(1)
                    raise
            else:
                from .suites.filters_v2 import run_filter_suite
                results = run_until_valid(adapter, lambda: run_filter_suite(
                    adapter, cal, use_ui=(do_ui and client is not None), test_filter=test_filter), _takes_of("filters_v2"))

            # What a control did not set counts against the tests judged on it, here as in a run of whole suites.
            suite = importlib.import_module(f".suites.{'oscillators' if single_suite == 'oscillators' else 'filters_v2'}", package="audio_ears")
            from .core.capture import get_run_id
            adapter.ledger.charge([r for r in results if isinstance(r, dict)],
                                  _judged_on(suite), get_run_id)
            controls = adapter.ledger.lines()
            for line in controls:
                print(f"  UI controls: {line}")

            for r in results:
                if not isinstance(r, dict):
                    continue
                r.setdefault("internal_score", r.get("objective_score"))
                if path_mode == "ui":
                    r.setdefault("ui_score", r.get("objective_score"))
                status = "PASS" if r.get("passed") else "FAIL"
                int_s = r.get('internal_score')
                ur22_s = r.get('ur22_score')
                ui_s = r.get('ui_score')
                path_info = f"INT={int_s}" if int_s is not None else ""
                if ur22_s is not None: path_info += f" UR22={ur22_s}"
                if ui_s is not None: path_info += f" UI={ui_s}"
                if r.get("objective_score") is None:
                    print(f"  {r['name']}: material of {r.get('material_of', '?')} (no score of its own)")
                    continue
                print(f"  {r['name']}: {r.get('objective_score', 0):.1f}/10 {status} [{path_info}]")

            # Generate HTML report (even for single tests)
            from .core.report_html_v2 import save_html_report_v2
            from .core.gates import build_release_decision
            from .core.report_json import save_json_report
            gate_results = {}
            decision = build_release_decision(**gate_results) if gate_results else type('D', (), {
                'release_allowed': False, 'blockers': [], 'gates': {},
                'all_tests': lambda self: results,
            })()
            output_dir = Path("quality_results")
            suite_label = "single-" + args.test.replace(",", "_")
            html_path = save_html_report_v2(
                output_dir, suite_label, decision, cal, {},
                test_results=results, tier="dev")
            print(f"\n  HTML Report: {html_path}")
            # WP-185: Also write individual metrics JSONs
            save_json_report(output_dir, suite_label, cal, {}, results, [])
        finally:
            # UR22 stop is handled by filters_v2.py internally.
            # Only cleanup the remote file here.
            try: cleanup_ur22_session()
            except: pass
            try:
                if client: client.close()
            except: pass
            try: ws.close()
            except: pass
            print("  Connections closed.")
        all_passed = all(r.get("passed") for r in results) and not adapter.ledger.errors if results else False
        code = _open_code(results or [], adapter.ledger)
        sys.exit(code if code is not None else 0 if all_passed else 1)

    # ── Standalone validators (no audio connection needed) ──
    standalone_validation = not args.suite and not args.tier
    if args.validate_vst3 and standalone_validation:
        from .suites.validators import validate_vst3
        result = validate_vst3(args.validate_vst3)
        print(f"pluginval: {'PASS' if result['passed'] else 'FAIL'}")
        if not result["passed"]:
            print(result.get("stdout", "")[-1000:])
        sys.exit(0 if result["passed"] else 1)

    if args.validate_clap and standalone_validation:
        from .suites.validators import validate_clap
        result = validate_clap(args.validate_clap)
        print(f"clap-validator: {'PASS' if result['passed'] else 'FAIL'}")
        if not result["passed"]:
            print(result.get("stdout", "")[-1000:])
        sys.exit(0 if result["passed"] else 1)

    if args.rt_lint and standalone_validation:
        from .suites.validators import rt_lint
        result = rt_lint(args.rt_lint)
        print(f"RT Lint ({result['label']}): {result['finding_count']} findings")
        for f in result["findings"][:20]:
            print(f"  {f['pattern']}: {f['location']}")
        sys.exit(0 if result["clean"] else 1)

    # ── Determine what to run ──
    if not args.suite and not args.tier:
        parser.print_help()
        sys.exit(0)

    tier = args.tier or "dev"
    suites_to_run = _suites_of(args)
    full_suite_mode = tier == "release" or args.suite == "all"

    # Auto-UI: When running any suite, automatically include UI path
    # unless explicitly disabled with --no-ui or --path internal.
    # "IMMER 3 Pfade" — every suite run must cover INT + UR22 + UI.
    path_mode = getattr(args, "path", "all")
    want_ui = not args.no_ui and path_mode not in ("internal",)
    auto_ui = bool(args.suite) and want_ui

    # ── Audio test suite — deterministic lifecycle ──
    from .core.fixtures import load_fixture
    from .core.capture import WAV_DIR, collect_ur22_signal_results
    from .core.calibrate import calibrate_session, collect_run_metadata, metadata_problems, recalibrate_ur22
    from .core.path_scoring import attach_ur22_scores, merge_path_results, ui_path_summary, ui_path_line
    from .core.report_html_v2 import save_html_report_v2
    from .core.report_json import save_json_report
    from .core.ws import start_drain, ws_connect, ws_send_text
    from .core.gates import (GateID, evaluate_gate_a, evaluate_gate_b, evaluate_gate_c,
                             evaluate_gate_d, evaluate_gate_e, evaluate_gate_f, gate_e_results,
                             build_release_decision)
    from .listening.workflow import load_completed_listening_results, prepare_listening_package
    from .suites.validators import detect_supported_plugin_formats, discover_plugin_artifact

    print(f"\n{'='*60}")
    print(f"  WorldSynth Quality Report — Tier: {(tier or 'legacy').upper()}")
    print(f"{'='*60}")

    # ── PREFLIGHT: Ensure all 3 paths are ready ──
    if args.suite and want_ui:
        import subprocess as _pf_sp
        import socket as _pf_sock

        pf_errors = []
        from .core.ws import WS_HOST as _pf_ws_host, WS_PORT as _pf_ws_port

        # 1. Engine WS reachable?
        try:
            _s = _pf_sock.socket(_pf_sock.AF_INET, _pf_sock.SOCK_STREAM)
            _s.settimeout(3)
            _s.connect((_pf_ws_host, _pf_ws_port))
            _s.close()
            print("  [PREFLIGHT] Engine WS:  OK")
            # What engine this is: a debug build is not measured (#547).
            from .core.engine_info import engine_info, debug_refusal
            _pf_info = engine_info()
            print(f"  [PREFLIGHT] Engine:     {(_pf_info or {}).get('build', 'unknown')} build, {(_pf_info or {}).get('voices', '?')} voices")
            _pf_refused = debug_refusal(_pf_info)
            if _pf_refused:
                pf_errors.append(_pf_refused)
        except Exception as e:
            pf_errors.append(f"Engine WS {_pf_ws_host}:{_pf_ws_port} not reachable: {e}")

        # 2. UR22 device available, when the run records over it (arecord is
        # managed by ur22_capture_start(), not manually).
        from .core.preflight import ur22_preflight
        from .core.site import appliance_command

        def _pf_arecord_list():
            _ar = _pf_sp.run(appliance_command("arecord -l"), capture_output=True, text=True, timeout=5)
            return _ar.stdout if _ar.returncode == 0 else None

        _pf_ur22_error, _pf_ur22_line = ur22_preflight(path_mode, _pf_arecord_list)
        if _pf_ur22_error:
            pf_errors.append(_pf_ur22_error)
        else:
            print(f"  [PREFLIGHT] {_pf_ur22_line}")

        # 3. UI running? Try to connect, if not running try to start it
        ui_launched = False
        try:
            from ui_test import UITestClient as _PfClient
            _pf_c = _PfClient()
            _pf_c.close()
            print("  [PREFLIGHT] UI:         OK (already running)")
        except Exception:
            print("  [PREFLIGHT] UI:         not running — attempting auto-start...")
            try:
                # The UI reads the engine's token from this machine (#536):
                # fetch it from the engine's host if it is not here yet.
                from audio_ears.core.engine_token import engine_token
                engine_token(_pf_ws_host)
                _ui_cmd = [
                    "worldsynth", "--ui-only",
                    "--ui-path", str(Path(__file__).resolve().parent.parent / "ui" / "dist"),
                    "--ws-url", f"ws://{_pf_ws_host}:{_pf_ws_port}",
                ]
                _pf_sp.Popen(_ui_cmd, stdout=_pf_sp.DEVNULL, stderr=_pf_sp.DEVNULL)
                import time as _pf_time
                _pf_time.sleep(3)
                # Verify UI started
                try:
                    _pf_c2 = _PfClient()
                    _pf_c2.close()
                    ui_launched = True
                    print("  [PREFLIGHT] UI:         OK (auto-started)")
                except Exception:
                    pf_errors.append("UI auto-start failed — worldsynth --ui-only did not respond")
            except Exception as e:
                pf_errors.append(f"UI auto-start failed: {e}")

        if pf_errors:
            print(f"\n  {'='*56}")
            print(f"  PREFLIGHT FAILED — suite will NOT start")
            print(f"  {'='*56}")
            for err in pf_errors:
                print(f"  !! {err}")
            print(f"\n  All 3 paths (INT + UR22 + UI) must be ready.")
            print(f"  Use --no-ui to skip the UI path.")
            raise SystemExit(1)
    else:
        # Without the preflight of the three paths (a run without the UI, as
        # on the appliance): a debug build is not measured either (#547).
        from .core.engine_info import engine_info, debug_refusal
        _info = engine_info()
        print(f"  Engine: {(_info or {}).get('build', 'unknown')} build, {(_info or {}).get('voices', '?')} voices")
        _refused = debug_refusal(_info)
        if _refused:
            print(f"  ERROR: {_refused}")
            raise SystemExit(2)

    # Rate and period, on either way above: the suites analyse at 48 kHz and
    # 128 frames, and a run on anything else is an error before its first test.
    from .core.engine_info import engine_info as _engine_info, runtime_refusal
    _runtime = runtime_refusal(_engine_info())
    if _runtime:
        print(f"  RUN ERROR: {_runtime}")
        raise SystemExit(2)
    if args.new_baselines:
        from .core import baselines
        _asked = baselines.refusal(suites_to_run, args.via_ui or want_ui, _info := _engine_info())
        if _asked:
            print(f"  ERROR: {_asked}")
            raise SystemExit(2)
        baselines.record_with(_info)
        print(f"  NEW BASELINES: the recordings of {_info['commit']} are kept, nothing is compared")

    ws = ws_connect()
    start_drain(ws)  # send-only connection, see start_drain
    ws_send_fn = lambda text: ws_send_text(ws, text)

    client = None
    if args.via_ui or full_suite_mode or auto_ui:
        from ui_test import UITestClient
        try:
            client = UITestClient()
            print("[3-path] UI TestHarness connected — INT + UR22 + UI active")
        except Exception:
            if full_suite_mode or auto_ui:
                raise RuntimeError("Suite run requires an active UI TestHarness connection (use --no-ui to skip)")
            raise

    print(f"  WS Connections: {2 if client else 1}")

    # What the run ended as, for whoever started it: 0 released, 1 not
    # released (a gate blocks, a test below its target), 3 the suite broke
    # off. It ended with 0 in every case, and `rc=0` in a chain's log said
    # nothing (audit 2026-11-25, H2).
    outcome_code = 3
    try:
        fixture = load_fixture("worldsynth")
        from .core.transport import TransportAdapter, run_until_valid
        adapter = TransportAdapter(ws_send=ws_send_fn, client=client, fixture=fixture)
        adapter.build_param_map()

        from .suites.worldsynth_marker import WorldSynthMarker
        marker = WorldSynthMarker(client=client, fixture=fixture, ws_send=ws_send_fn)

        # UR22 capture; none for the internal path alone (an engine
        # of its own on a development desktop, which has no UR22, #536).
        ur22_active = False
        from .core.ur22 import ur22_capture_start, ur22_capture_stop
        if path_mode == "internal":
            print("  UR22 Loopback: SKIPPED (--path internal)")
        else:
            try:
                ur22_capture_start("+".join(suites_to_run[:2]) + ("+more" if len(suites_to_run) > 2 else ""))
                ur22_active = True
                print("  UR22 Loopback: ACTIVE")
            except Exception as e:
                print(f"  UR22 Loopback: FAILED ({e})")
                if full_suite_mode:
                    raise RuntimeError("Full-suite run requires active UR22 loopback capture") from e

        ws_send_fn('{"cmd":"ping"}')
        print("  WS Health: OK")

        # Calibration
        from audio_ears.core.engine_status import clear_restarts, read_xrun_counters, xrun_delta
        clear_restarts()
        xruns_before = read_xrun_counters()
        cal = calibrate_session(adapter, marker)
        suite_capture_started_at = time.time()

        # ── Run suites ──
        all_results = []
        ui_executed_suites = []
        ur22_scored_suites = []
        suite_ur22_semantic = {}
        pending_ur22_scoring = []
        suite_recording_maps = {}
        output_dir = Path("quality_results")

        from audio_ears.suites.table import SUITE_RUNNERS

        # A name that is no suite ends the run here. (It was skipped with a
        # line in the log, and the run went on to report "RELEASE: GO" with
        # 0 of 0 tests and an exit code of 0.)
        unknown = [name for name in suites_to_run if name not in SUITE_RUNNERS]
        if unknown:
            print(f"  Unknown suite: {', '.join(unknown)}")
            print(f"  Known: {', '.join(sorted(SUITE_RUNNERS))}")
            sys.exit(2)

        # Only these groups of a suite that knows groups (as on the appliance).
        if groups_filter:
            print(f"  Groups filter: {groups_filter}")

        def _run_suite_path(runner, use_ui: bool) -> list[dict]:
            adapter.ui_asked = use_ui
            takes = _takes_of(runner.__module__.rpartition(".")[2])
            params = inspect.signature(runner).parameters
            kwargs = {}
            if "test_filter" in params and groups_filter:
                kwargs["test_filter"] = groups_filter
            if "use_ui" in params:
                out = run_until_valid(adapter, lambda: runner(adapter, cal, use_ui=use_ui, **kwargs), takes)
            else:
                adapter.internal_mode = not use_ui
                out = run_until_valid(adapter, lambda: runner(adapter, cal, **kwargs), takes)
            # A suite may return its tests keyed by name (scene_morph does);
            # the rest of the run works on a list of test results.
            if isinstance(out, dict):
                out = [dict(test, name=test.get("name", name)) for name, test in out.get("tests", {}).items()]
            adapter.ui_asked = False
            return out

        for suite_name in suites_to_run:
            print(f"\n{'='*60}")
            print(f"  SUITE: {suite_name}")
            print(f"{'='*60}")

            if suite_name not in SUITE_RUNNERS:
                print(f"  Unknown suite: {suite_name}")
                continue

            mod_name, func_name = SUITE_RUNNERS[suite_name]
            mod = importlib.import_module(f".{mod_name}", package="audio_ears")
            runner = getattr(mod, func_name)
            adapter.ledger.suite = suite_name
            suite_ur22_semantic[suite_name] = getattr(mod, "score_ur22_semantic", None)
            result_recording_map = getattr(mod, "get_result_recording_map", lambda: {})()
            suite_recording_maps[suite_name] = result_recording_map

            # 2-phase run: INT first, then UI rerun.
            # Active for: full_suite_mode, auto_ui (any --suite with UI available), or --via-ui
            do_two_phase = full_suite_mode or (auto_ui and client is not None)
            if do_two_phase:
                results = _run_suite_path(runner, use_ui=False)
                # Suites that fill their recording map while they run (colored_noise,
                # quality_tiers) had an empty one here: read before the run, it left
                # their recordings without an analogue comparison.
                result_recording_map = getattr(mod, "get_result_recording_map", lambda: {})()
                suite_recording_maps[suite_name] = result_recording_map
                for result in results:
                    result.setdefault("suite", suite_name)
                    result.setdefault("internal_score", result.get("objective_score"))

                print(f"\n  UI RERUN: {suite_name}")
                print(f"  {'-'*56}")
                ui_results = _run_suite_path(runner, use_ui=True)
                for result in ui_results:
                    result.setdefault("suite", suite_name)
                merge_path_results(results, ui_results)
                if ui_results:
                    ui_executed_suites.append(suite_name)
                # Only attach UR22 scores if the suite didn't set them internally.
                # filters_v2 sets ur22_score during _add_ur22_scores() in Phase 2.
                has_ur22 = any(r.get("ur22_score") is not None for r in results)
                if result_recording_map and not has_ur22:
                    pending_ur22_scoring.append((suite_name, results, result_recording_map, "ui_"))
                if has_ur22 or result_recording_map:
                    ur22_scored_suites.append(suite_name)
            else:
                use_ui = bool(client) and args.via_ui
                results = _run_suite_path(runner, use_ui=use_ui)
                # Suites that fill their recording map while they run (colored_noise,
                # quality_tiers) had an empty one here: read before the run, it left
                # their recordings without an analogue comparison.
                result_recording_map = getattr(mod, "get_result_recording_map", lambda: {})()
                suite_recording_maps[suite_name] = result_recording_map
                for result in results:
                    result.setdefault("suite", suite_name)
                    # run_filter_suite now sets internal_score, ur22_score, ui_score internally.
                    # Only set defaults for scores not already set by the suite.
                    result.setdefault("internal_score", result.get("objective_score"))
                if use_ui:
                    ui_executed_suites.append(suite_name)
                # run_filter_suite() scores UR22/UI internally. Every other suite
                # is scored here: the loopback records internal runs as well, so
                # they are verified instead of leaving Gate D on "calibration invalid".
                ur22_has = any(r.get("ur22_score") is not None for r in results)
                if result_recording_map and not ur22_has:
                    pending_ur22_scoring.append((suite_name, results, result_recording_map, "ui_" if use_ui else ""))
                if ur22_has or result_recording_map:
                    ur22_scored_suites.append(suite_name)

            for result in results:
                result.setdefault("suite", suite_name)
            # A test judged on a take whose values a control did not set has not passed through the UI.
            from .core.capture import get_run_id
            charged = adapter.ledger.charge(results, _judged_on(mod), get_run_id)
            if charged:
                print(f"  UI path: {charged} tests of {suite_name} heard values that their control did not set")
            all_results.extend(results)
        adapter.ledger.suite = ""  # from here on every result says its own

        # Stop UR22 (safety — filters_v2 already stops it internally,
        # but if suite crashed before reaching that point, clean up here)
        try:
            from .core.ur22 import get_ur22_start_time
            if get_ur22_start_time() is not None:
                ur22_capture_stop()
        except Exception:
            pass
        if pending_ur22_scoring and ur22_active:
            recalibrate_ur22(cal)
            for suite_name, score_results, result_recording_map, capture_prefix in pending_ur22_scoring:
                attach_ur22_scores(score_results, result_recording_map, cal, capture_prefix=capture_prefix)
                # A suite may measure its own quantities on the loopback as well,
                # beyond "the analogue signal is the capture".
                semantic = suite_ur22_semantic.get(suite_name)
                if semantic is not None:
                    semantic(score_results, cal)

        # ── Evaluate 6 Gates ──
        print(f"\n{'='*60}")
        print("  GATE EVALUATION")
        print(f"{'='*60}")

        # Gate A: Format Compliance (only in release tier)
        gate_a = None
        if full_suite_mode:
            from .suites.validators import validate_clap, validate_vst3
            supported_formats = detect_supported_plugin_formats()
            clap_target = args.validate_clap or discover_plugin_artifact("clap")
            vst3_target = args.validate_vst3 or discover_plugin_artifact("vst3")
            required_formats = set(supported_formats)
            skipped_formats = {}
            if clap_target or "clap" in supported_formats or full_suite_mode:
                required_formats.add("clap")
            if args.validate_vst3 or vst3_target or "vst3" in supported_formats:
                required_formats.add("vst3")
            else:
                skipped_formats["vst3"] = "Skipped for this run: no VST3 build target or artifact detected"
            clap_result = validate_clap(clap_target) if clap_target else None
            vst3_result = validate_vst3(vst3_target) if vst3_target else None
            gate_a = evaluate_gate_a(
                vst3_result=vst3_result,
                clap_result=clap_result,
                required_formats=sorted(required_formats),
                skipped_formats=skipped_formats,
            )
            print(f"  Gate A (Format):  {'PASS' if gate_a.passed else 'FAIL'} — {gate_a.summary}")

        # Gate B: RT Safety. Xruns the engine counted from before the
        # calibration to here; None if the counters could not be read.
        xruns_after = read_xrun_counters()
        xrun_count = xrun_delta(xruns_before, xruns_after)
        print(f"  Engine xruns: before={xruns_before} after={xruns_after} → "
              f"{'not measured' if xrun_count is None else xrun_count}")
        from .core.gates import hold_to_target, name_the_gate
        unnamed = name_the_gate(all_results)
        if unnamed:
            print(f"  {len(unnamed)} results named no gate and count as quality tests: {', '.join(unnamed[:8])}")
        below = hold_to_target(all_results)
        if below:
            print(f"  {len(below)} tests said passed with less than the target and did not: {', '.join(below[:8])}")
        stress_results = [r for r in all_results if r.get("gate") == "rt_safety"]
        from .core.capture import _is_local_appliance
        gate_b = evaluate_gate_b(
            decides=_is_local_appliance(),
            xrun_count=xrun_count,
            stress_result={"passed": all(r["passed"] for r in stress_results),
                          "score": sum(r["objective_score"] for r in stress_results) / max(1, len(stress_results)),
                          "detail": f"{len(stress_results)} stress tests"} if stress_results else None,
        )
        print(f"  Gate B (RT):      {'NOT DECIDED' if gate_b.undecided else 'PASS' if gate_b.passed else 'FAIL'} — {gate_b.summary}")

        # Gate C: Objective DSP
        dsp_results = [r for r in all_results if r.get("gate") in ("hard", "quality", "digital")]
        gate_c = None
        if full_suite_mode or dsp_results:
            gate_c = evaluate_gate_c(dsp_results)
            print(f"  Gate C (DSP):     {'PASS' if gate_c.passed else 'FAIL'} — {gate_c.summary}")

        # Gate D: Analog Verification
        # The recordings of this run: every recording writes its marker anew.
        # Without the bound, every marker any earlier run had left in the
        # directory was read (1061 of them on 2026-11-22: six minutes of
        # each run from the laptop). The runner on the appliance has always
        # read its own only.
        ur22_checked = collect_ur22_signal_results(modified_after=suite_capture_started_at)
        from audio_ears.core import ur22_align, ur22_session
        from audio_ears.core.ur22 import UR22_LOCAL_SESSION as _session_copy
        _session_clock = ur22_align.read_session_clock(_session_copy, cal.get("sample_rate", 48000))
        if _session_clock is not None:
            _events = _session_clock.loss_events()
            _seconds = _session_clock.times[-1] - _session_clock.times[0]
            _ppm = _session_clock.rate_offset_ppm()
            print(f"  UR22 stream: {_session_clock.step_loss_ms():.0f} ms lost in {_seconds:.0f} s"
                  f" (interface clock {_ppm:+.1f} ppm against the system clock,"
                  f" {abs(_ppm) * 1e-6 * _seconds * 1000.0:.1f} ms of drift)"
                  + (f", {len(_events)} step(s) of 3 ms or more: "
                     + ", ".join(f"{ms:.0f} ms at +{at:.0f} s" for at, ms in _events[:8]) if _events else ""))
        gate_d = evaluate_gate_d(
            cal, ur22_checked, all_results,
            capture_checked=ur22_active, capture_overruns=ur22_session.last_overruns,
            analog_path=path_mode != "internal",
        )
        _d_state = "N/A " if path_mode == "internal" else ("PASS" if gate_d.passed else "FAIL")
        print(f"  Gate D (Analog):  {_d_state} — {gate_d.summary}")

        # Gate E: Premium Quality
        premium_results = gate_e_results(all_results)
        gate_e = None
        if full_suite_mode or premium_results:
            gate_e = evaluate_gate_e(premium_results)
            print(f"  Gate E (Premium): {'PASS' if gate_e.passed else 'FAIL'} — {gate_e.summary}")

        # The pass through the UI: no gate reads it, so it is read here.
        ui_path = ui_path_summary(all_results, adapter.ledger.why_unmeasured)
        if ui_path is not None:
            state = "FAIL" if ui_path["failed"] else "NOT MEASURED" if ui_path["unmeasured"] else "PASS"
            print(f"  UI path:          {state} — {ui_path_line(ui_path)}")

        controls = adapter.ledger.lines()
        for line in controls:
            print(f"  UI controls:      {line}")

        # Gate F: Listening (only in release tier, placeholder)
        gate_f = None
        if full_suite_mode:
            listening_results = load_completed_listening_results(output_dir)
            gate_f = evaluate_gate_f(listening_results)
            print(f"  Gate F (Listen):  {'PASS' if gate_f.passed else 'FAIL'} — {gate_f.summary}")

        # Reports
        metadata = collect_run_metadata()
        run_problems = metadata_problems(metadata)
        metadata["run_problems"] = run_problems
        for problem in run_problems:
            print(f"  RUN ERROR: {problem}")
        metadata["tier"] = tier or "legacy"
        metadata["ur22_active"] = ur22_active
        metadata["via_ui"] = bool(ui_executed_suites)
        metadata["full_suite_mode"] = full_suite_mode
        metadata["executed_suites"] = list(suites_to_run)
        metadata["ui_executed_suites"] = list(ui_executed_suites)
        metadata["ui_controls"] = controls
        metadata["ur22_scored_suites"] = list(ur22_scored_suites)
        metadata["supported_plugin_formats"] = detect_supported_plugin_formats()
        metadata["validation_targets"] = {
            "clap": args.validate_clap or discover_plugin_artifact("clap"),
            "vst3": args.validate_vst3 or discover_plugin_artifact("vst3"),
        }

        suite_label = args.suite or tier or "dev"
        if full_suite_mode:
            try:
                listening_package = prepare_listening_package(
                    output_dir=output_dir,
                    suite_label=suite_label,
                    test_results=all_results,
                    suite_recording_maps=suite_recording_maps,
                    calibration=cal,
                )
                metadata["listening_package_dir"] = listening_package["package_dir"]
                metadata["listening_package_cases"] = listening_package["case_count"]
                metadata["listening_handover_html"] = listening_package["handover_html"]
                print(
                    f"  Listening Package: {listening_package['package_dir']} "
                    f"({listening_package['case_count']} cases)"
                )
                if gate_f and not gate_f.passed and gate_f.tests:
                    gate_f.tests[0]["detail"] = (
                        f"Not yet performed | prepared {listening_package['case_count']} cases at "
                        f"{listening_package['package_dir']} | handover: {listening_package['handover_html']}"
                    )
                    gate_f.summary = (
                        f"No listening tests performed | package with "
                        f"{listening_package['case_count']} cases prepared"
                    )
            except Exception as exc:
                metadata["listening_package_error"] = str(exc)
                print(f"  Listening Package: ERROR — {exc}")
                if gate_f and not gate_f.passed and gate_f.tests:
                    gate_f.tests[0]["detail"] = (
                        "Not yet performed | listening package generation failed: "
                        f"{exc}"
                    )

        # Build release decision
        decision = build_release_decision(gate_a, gate_b, gate_c, gate_d, gate_e, gate_f)
        if ui_path is not None and ui_path["failed"]:
            decision.path_blockers.append(f"UI path: {ui_path_line(ui_path)}")
        if adapter.ledger.errors:
            decision.path_blockers.append(f"UI controls: {controls[0]}")
        if adapter.ledger.unmeasured:
            decision.path_blockers.append(f"UI path: not measured: {', '.join(adapter.ledger.without_result())}")

        save_json_report(output_dir, suite_label, cal, metadata, all_results, [], decision=decision)
        html_path = save_html_report_v2(
            output_dir,
            suite_label,
            decision,
            cal,
            metadata,
            test_results=all_results,
            tier=tier or "dev",
        )
        print(f"\n  HTML Report: {html_path}")
        print(f"  JSON Report: {output_dir / f'{suite_label}_summary.json'}")

        # Release decision
        print(f"\n  {'='*40}")
        verdict = decision.verdict
        print(f"  RELEASE: {verdict}")
        # Timing unchecked is not a failure of what was judged: the run ends 0.
        outcome_code = 0 if verdict in ("GO", "TIMING UNCHECKED") else 1
        if run_problems:
            # Not a result: what was measured is not known (#547).
            print(f"  RUN ERROR: {len(run_problems)} problem(s) with what was measured, see above")
            outcome_code = 2
        elif (code := _open_code(all_results, adapter.ledger, decision.gates.values())) is not None:
            print(f"  NOT MEASURED: {len(adapter.ledger.unmeasured)} test(s), the machine did not run during their recordings; "
                  f"{adapter.ledger.unjudged} times a late window is to be judged (scripts/ui-lateness.py)")
            outcome_code = code
        if verdict == "NO-GO":
            for b in decision.blockers:
                print(f"    BLOCKER: {b}")
        print(f"  {'='*40}")

        decisive_results = [r for r in all_results if not r.get("informational")]
        info_count = len(all_results) - len(decisive_results)
        # What was compared with nothing has no score to count.
        unchecked = sum(1 for r in decisive_results if r.get("not_checked"))
        decisive_results = [r for r in decisive_results if not r.get("not_checked")]
        total = sum(r.get("objective_score", 0) for r in decisive_results)
        max_s = len(decisive_results) * 10
        pct = total / max(1, max_s) * 100
        passed = sum(1 for r in decisive_results if r.get("passed"))
        print(
            f"\n  OVERALL: {total:.1f}/{max_s} ({pct:.0f}%) — "
            f"{passed}/{len(decisive_results)} passed, {info_count} informational"
            + (f", {unchecked} NOT CHECKED (no baseline)" if unchecked else "")
        )
        if ui_path is not None:
            print(
                f"  UI PATH: {ui_path['points']:.1f}/{ui_path['max']} "
                f"({ui_path['points'] / max(1, ui_path['max']) * 100:.0f}%) — {ui_path_line(ui_path)}"
            )

    except Exception as _suite_exc:
        import traceback
        print(f"\n  !! SUITE ERROR: {_suite_exc}", flush=True)
        traceback.print_exc()
    finally:
        try:
            from .core.ur22 import cleanup_ur22_session
            cleanup_ur22_session()
        except Exception:
            pass
        if client:
            try:
                client.close()
            except Exception:
                pass
        try:
            ws.close()
        except Exception:
            pass
        print("  Connections closed.")
    sys.exit(outcome_code)


if __name__ == "__main__":
    main()
