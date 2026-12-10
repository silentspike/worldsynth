"""A wavetable file through the UI's own import: the engine reads no file, the editor does and sends the series.

The file is written here and read by the code of the UI (ui/src/lib/audio/wav.ts),
run in Node. A machine without one cannot take this measurement; it is not
replaced by a second reader written in Python, which would measure itself.
"""
from __future__ import annotations

import json
import os
import shutil
import struct
import subprocess
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[2]
READER = ROOT / "ui" / "src" / "lib" / "audio" / "wav.ts"
CYCLE = 1000  # not the 2048 an importer might take for granted: the file says so in its `clm ` chunk


def node() -> str | None:
    """A Node that runs TypeScript as it is (22.18 and later)."""
    path = os.environ.get("WORLDSYNTH_NODE") or shutil.which("node")
    if path is None:
        return None
    said = subprocess.run([path, "--version"], capture_output=True, text=True).stdout.strip().lstrip("v")
    try:
        major, minor = (int(part) for part in said.split(".")[:2])
    except ValueError:
        return None
    return path if (major, minor) >= (22, 18) else None


def why_not() -> str | None:
    return None if node() else "this machine has no Node 22.18 or later to run the UI's import"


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


def read_as_the_ui_does(path: Path) -> list[float]:
    """The series the editor would send for this file."""
    program = (f"import {{ readFileSync }} from 'node:fs'; import {{ firstCycle, parseWav, sineSeries }} from {json.dumps(READER.as_uri())};"
               "const b = readFileSync(process.argv[1]); const wav = parseWav(b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength));"
               "console.log(JSON.stringify(wav && sineSeries(firstCycle(wav, 2048), 32)));")
    ran = subprocess.run([node() or "node", "--input-type=module", "-e", program, str(path)], capture_output=True, text=True, timeout=60)
    if ran.returncode != 0:
        raise RuntimeError(f"the UI's import did not run: {ran.stderr.strip()[-400:]}")
    series = json.loads(ran.stdout)
    if not series:
        raise RuntimeError("the UI's import refused the file")
    return series
