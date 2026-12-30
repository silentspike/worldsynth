"""A wavetable file through the UI's own import: the engine reads no file, the editor does and sends the series.

The file is written here and read by the code of the UI (ui/src/lib/audio/wav.ts),
run in Node. It is not replaced by a second reader written in Python, which
would measure itself. For a machine without Node, data/wav_import_read.json
holds what that code read, and from what: it counts for the same reader and the
same file only, byte for byte. Where there is a Node, a test reads the file
anew and compares. After a change of either:

    python -m audio_ears.core.wav_import
"""
from __future__ import annotations

import hashlib
import json
import os
import shutil
import struct
import subprocess
import tempfile
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[2]
READER = ROOT / "ui" / "src" / "lib" / "audio" / "wav.ts"
READ = ROOT / "audio_ears" / "data" / "wav_import_read.json"
SAMPLES, PARTIALS = 2048, 32  # of a cycle and of a series, as the editor asks for them (WavetableEditor.svelte; a test compares)
CYCLE = 1000  # not the 2048 an importer might take for granted: the file says so in its `clm ` chunk


def node() -> str | None:
    """A Node that runs TypeScript as it is (22.18 and later)."""
    path = os.environ.get("WORLDSYNTH_NODE") or shutil.which("node")
    if path is None:
        return None
    try:
        said = subprocess.run([path, "--version"], capture_output=True, text=True).stdout.strip().lstrip("v")
        major, minor = (int(part) for part in said.split(".")[:2])
    except (OSError, ValueError):  # no program there, or one that says no version
        return None
    return path if (major, minor) >= (22, 18) else None


def why_not() -> str | None:
    # What is kept first: the registry asks this at every import, and to ask for Node starts a program.
    kept = READER.exists() and json.loads(READ.read_text())["reader_sha256"] == _sha256(READER)
    if kept or node():
        return None
    why = "this machine has no Node 22.18 or later to run the UI's import, and "
    if not READER.exists():
        return why + f"{READER.relative_to(ROOT)} is not here to say which version of it was kept"
    return why + "what is kept was read by another version of it"


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def write_wav(path: Path, series: list[float], cycles: int = 4) -> None:
    """Stereo, 24 bits, a chunk of odd size before the data; the series on the left, silence on the right."""
    t = np.arange(CYCLE * cycles) / CYCLE
    left = sum(size * np.sin(2.0 * np.pi * (k + 1) * t) for k, size in enumerate(series))
    if np.max(np.abs(left)) > 1.0:
        raise ValueError("the wave does not fit into the file")
    raw = np.round(left * 8388607).astype(np.int64)
    data = b"".join(int(v).to_bytes(3, "little", signed=True) + b"\0\0\0" for v in raw)

    def chunk(name: bytes, body: bytes) -> bytes:
        return name + struct.pack("<I", len(body)) + body + (b"\0" if len(body) % 2 else b"")

    body = (chunk(b"fmt ", struct.pack("<HHIIHH", 1, 2, 48000, 48000 * 6, 6, 24))
            + chunk(b"clm ", f"<!>{CYCLE} 10000000 wave".encode()) + chunk(b"note", b"odd") + chunk(b"data", data))
    path.write_bytes(b"RIFF" + struct.pack("<I", 4 + len(body)) + b"WAVE" + body)


def read_by() -> str:
    """What reads a file here, for the log of a take: the code of the UI now, or what it read before."""
    how = f"read now by {READER.name} in Node" if node() else f"no Node here, kept in {READ.name} as {READER.name} read it"
    return f"{how} (reader sha256 {_sha256(READER)[:12]})"


def read_as_the_ui_does(path: Path) -> list[float]:
    """The series the editor would send for this file."""
    if not node():
        read = json.loads(READ.read_text())
        if (read["reader_sha256"], read["file_sha256"]) != (_sha256(READER), _sha256(path)):
            raise RuntimeError("no Node 22.18 or later here, and the UI's import was not run on this file before")
        return read["series"]
    program = (f"import {{ readFileSync }} from 'node:fs'; import {{ firstCycle, parseWav, sineSeries }} from {json.dumps(READER.as_uri())};"
               "const b = readFileSync(process.argv[1]); const wav = parseWav(b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength));"
               f"console.log(JSON.stringify(wav && sineSeries(firstCycle(wav, {SAMPLES}), {PARTIALS})));")
    ran = subprocess.run([node(), "--input-type=module", "-e", program, str(path)], capture_output=True, text=True, timeout=60)
    if ran.returncode != 0:
        raise RuntimeError(f"the UI's import did not run: {ran.stderr.strip()[-400:]}")
    series = json.loads(ran.stdout)
    if not series:
        raise RuntimeError("the UI's import refused the file")
    return series


def record(series: list[float]) -> None:
    """Keep what the UI's import reads from the file of this series, for a machine that cannot run it."""
    if not node():
        raise RuntimeError("no Node 22.18 or later to run the UI's import")
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "table.wav"
        write_wav(path, series)
        read = {"reader_sha256": _sha256(READER), "file_sha256": _sha256(path), "series": read_as_the_ui_does(path)}
    READ.write_text(json.dumps(read, indent=1) + "\n")


if __name__ == "__main__":
    from audio_ears.suites.osc_test_registry import WT_IMPORT_SERIES
    record(WT_IMPORT_SERIES)
