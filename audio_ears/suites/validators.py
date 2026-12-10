"""Plugin validation — pluginval (VST3) + clap-validator (CLAP). Reported SEPARATELY."""
import subprocess
from pathlib import Path


def _candidate_roots(root: str | None = None) -> list[Path]:
    """Search both the UI workspace and the synth repo root for plugin artifacts."""
    module_root = Path(__file__).resolve().parents[2]
    candidates = [module_root, module_root.parent, Path.cwd()]
    if root is not None:
        candidates.insert(0, Path(root))

    unique: list[Path] = []
    seen: set[Path] = set()
    for candidate in candidates:
        resolved = candidate.resolve()
        if resolved in seen or not resolved.exists():
            continue
        seen.add(resolved)
        unique.append(resolved)
    return unique


def detect_supported_plugin_formats(build_file: str = "build.zig") -> list[str]:
    """Infer which plugin formats this workspace currently exposes."""
    formats: set[str] = set()
    for root in _candidate_roots():
        path = root / build_file
        if path.exists():
            text = path.read_text(errors="ignore")
            if "worldsynth.clap" in text or "Build CLAP plugin" in text:
                formats.add("clap")
            if ".vst3" in text.lower() or "Build VST3 plugin" in text:
                formats.add("vst3")

        if (root / "src" / "io" / "clap_plugin.zig").exists():
            formats.add("clap")
        if (root / "src" / "io" / "vst3_plugin.zig").exists():
            formats.add("vst3")

        if any((root / "zig-out").glob("**/*.clap")):
            formats.add("clap")
        if any((root / "zig-out").glob("**/*.vst3")):
            formats.add("vst3")

    return sorted(formats)


def discover_plugin_artifact(plugin_format: str, root: str = ".") -> str | None:
    """Find a built plugin artifact in common zig build output locations."""
    suffix = ".clap" if plugin_format == "clap" else ".vst3"
    for root_path in _candidate_roots(root):
        candidates = [
            root_path / "zig-out" / f"worldsynth{suffix}",
            root_path / "zig-out" / "lib" / f"worldsynth{suffix}",
            root_path / "zig-out" / "bin" / f"worldsynth{suffix}",
        ]
        for candidate in candidates:
            if candidate.exists():
                return str(candidate)
    return None


def validate_vst3(plugin_path: str, strictness: int = 10, timeout_ms: int = 60000) -> dict:
    """Run pluginval for VST3/VST/AU. Returns pass/fail + output.

    pluginval CLI: ./pluginval --strictness-level N --timeoutMs T <path>
    Docs: https://github.com/Tracktion/pluginval
    """
    try:
        result = subprocess.run(
            ["pluginval", "--strictness-level", str(strictness),
             "--timeoutMs", str(timeout_ms), plugin_path],
            capture_output=True, text=True, timeout=timeout_ms // 1000 + 30,
        )
        return {
            "format": "vst3",
            "passed": result.returncode == 0,
            "strictness": strictness,
            "stdout": result.stdout[-3000:],
            "stderr": result.stderr[-1000:],
        }
    except FileNotFoundError:
        return {"format": "vst3", "passed": False, "error": "pluginval not found"}
    except subprocess.TimeoutExpired:
        return {"format": "vst3", "passed": False, "error": "timeout"}


def validate_clap(plugin_path: str) -> dict:
    """Run clap-validator for CLAP plugins.

    CLI: clap-validator validate <path>
    Docs: https://github.com/free-audio/clap-validator
    """
    try:
        result = subprocess.run(
            ["clap-validator", "validate", plugin_path],
            capture_output=True, text=True, timeout=120,
        )
        return {
            "format": "clap",
            "passed": result.returncode == 0,
            "stdout": result.stdout[-3000:],
            "stderr": result.stderr[-1000:],
        }
    except FileNotFoundError:
        return {"format": "clap", "passed": False, "error": "clap-validator not found"}
    except subprocess.TimeoutExpired:
        return {"format": "clap", "passed": False, "error": "timeout"}


def rt_lint(src_dir: str = "src/dsp") -> dict:
    """Grep-based artifact scan for RT-unsafe patterns in audio code.

    This is a LINT, NOT a real RT-safety proof. For real RT verification,
    use LD_PRELOAD-based checkers or sanitizers.
    """
    patterns = ["allocator", "std.fs", "Mutex", "std.Thread", "std.debug.print"]
    findings = []
    try:
        for pattern in patterns:
            result = subprocess.run(
                ["grep", "-rn", pattern, src_dir],
                capture_output=True, text=True, timeout=10,
            )
            if result.stdout.strip():
                for line in result.stdout.strip().split("\n"):
                    findings.append({"pattern": pattern, "location": line.strip()})
    except Exception as e:
        findings.append({"pattern": "error", "location": str(e)})

    return {
        "type": "lint_artifact_scan",
        "label": "Grep-based lint — NOT a real RT-safety proof",
        "finding_count": len(findings),
        "findings": findings[:50],
        "clean": len(findings) == 0,
    }
