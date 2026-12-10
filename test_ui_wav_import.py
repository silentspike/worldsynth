#!/usr/bin/env python3
"""The wavetable editor reads WAV files of every common kind (#539, ui/src/lib/audio/wav.ts).

Eight files with a known sine (one cycle of 64 samples, amplitude 0.5) are
written here, `wav.ts` is bundled with esbuild and reads each under node:
PCM of 8, 16, 24 and 32 bits, float of 32 and 64, WAVE_FORMAT_EXTENSIBLE
in stereo (the first channel is taken), and a file with a chunk of odd size
before its data plus the `clm ` chunk a wavetable file names its cycle in.
Each sample has to come back within its format's quantisation.

The counter-proof runs the same files through the importer as it was
(ab3dfdc, WavetableEditor.svelte): it read every file as 16-bit mono and
stepped over chunks without their padding, and most come back wrong.

Run: python3 -m unittest test_ui_wav_import -v
"""
import json
import math
import struct
import subprocess
import tempfile
import unittest
from pathlib import Path

import ui_bundle
from audio_ears.core import site

CYCLE = 64
AMP = 0.5
RATE = 44100


def sine(n=CYCLE):
    return [AMP * math.sin(2 * math.pi * i / CYCLE) for i in range(n)]


def chunk(tag: bytes, body: bytes) -> bytes:
    pad = b"\x00" if len(body) & 1 else b""
    return tag + struct.pack("<I", len(body)) + body + pad


def fmt(format_tag, channels, bits, extensible=False):
    block = channels * bits // 8
    head = struct.pack("<HHIIHH", 0xFFFE if extensible else format_tag, channels, RATE, RATE * block, block, bits)
    if not extensible:
        return chunk(b"fmt ", head)
    # cbSize 22, valid bits, channel mask, subformat GUID (its first two bytes: the format).
    guid = struct.pack("<H", format_tag) + bytes.fromhex("000000001000800000aa00389b71")
    return chunk(b"fmt ", head + struct.pack("<HHI", 22, bits, 3) + guid)


def pcm(values, bits):
    out = bytearray()
    for v in values:
        if bits == 8:
            out += struct.pack("<B", max(0, min(255, round(v * 128) + 128)))
        elif bits == 16:
            out += struct.pack("<h", round(v * 32767))
        elif bits == 24:
            out += struct.pack("<i", round(v * 8388607))[:3]
        else:
            out += struct.pack("<i", round(v * 2147483647))
    return bytes(out)


def wave(*chunks: bytes) -> bytes:
    body = b"WAVE" + b"".join(chunks)
    return b"RIFF" + struct.pack("<I", len(body)) + body


def files():
    s = sine()
    stereo16 = b"".join(struct.pack("<hh", round(v * 32767), round(-0.9 * 32767)) for v in s)
    return {
        "pcm8": (wave(fmt(1, 1, 8), chunk(b"data", pcm(s, 8))), 1 / 128),
        "pcm16": (wave(fmt(1, 1, 16), chunk(b"data", pcm(s, 16))), 1 / 32768),
        "pcm24": (wave(fmt(1, 1, 24), chunk(b"data", pcm(s, 24))), 1 / 8388608),
        "pcm32": (wave(fmt(1, 1, 32), chunk(b"data", pcm(s, 32))), 1e-6),
        "float32": (wave(fmt(3, 1, 32), chunk(b"data", struct.pack(f"<{CYCLE}f", *s))), 1e-6),
        # Read into a Float32Array: float64 comes back at float32's step.
        "float64": (wave(fmt(3, 1, 64), chunk(b"data", struct.pack(f"<{CYCLE}d", *s))), 1e-7),
        "extensible_stereo": (wave(fmt(1, 2, 16, extensible=True), chunk(b"data", stereo16)), 1 / 32768),
        # A chunk of odd size first (padded to even), then the cycle length, then the data.
        "odd_chunk_clm": (wave(fmt(1, 1, 16), chunk(b"LIST", b"abc"), chunk(b"clm ", b"<!>64   "),
                               chunk(b"data", pcm(s, 16))), 1 / 32768),
    }


NEW = r"""
const w = require(process.argv[2]);
const fs = require('fs');
const out = {};
for (const f of process.argv.slice(3)) {
  const b = fs.readFileSync(f);
  const r = w.parseWav(b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength));
  out[require('path').basename(f, '.wav')] = r && { samples: Array.from(r.samples), rate: r.sampleRate, channels: r.channels, cycle: r.cycle };
}
console.log(JSON.stringify(out));
"""

# The importer as it was (ab3dfdc, ui/src/lib/components/WavetableEditor.svelte, parseWav).
OLD = r"""
function parseWav(buffer) {
  const view = new DataView(buffer);
  if (view.getUint32(0, false) !== 0x52494646) return null;
  if (view.getUint32(8, false) !== 0x57415645) return null;
  let offset = 12;
  while (offset < buffer.byteLength - 8) {
    const chunkId = view.getUint32(offset, false);
    const chunkSize = view.getUint32(offset + 4, true);
    if (chunkId === 0x64617461) {
      const dataOffset = offset + 8;
      const sampleCount = chunkSize / 2;
      const samples = new Float32Array(sampleCount);
      for (let i = 0; i < sampleCount; i++) samples[i] = view.getInt16(dataOffset + i * 2, true) / 32768;
      return samples;
    }
    offset += 8 + chunkSize;
  }
  return null;
}
const fs = require('fs');
const out = {};
for (const f of process.argv.slice(2)) {
  const b = fs.readFileSync(f);
  let r = null;
  try { r = parseWav(b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength)); } catch (e) { r = null; }
  out[require('path').basename(f, '.wav')] = r && { samples: Array.from(r) };
}
console.log(JSON.stringify(out));
"""


def worst_error(read, tolerance):
    """How far the samples read lie from the sine, in units of the format's step (None: not read)."""
    if not read or len(read["samples"]) < CYCLE:
        return None
    want = sine()
    return max(abs(a - b) for a, b in zip(read["samples"][:CYCLE], want)) / tolerance


class WavImport(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory(dir=site.work_tmp())
        tmp = Path(cls.tmp.name)
        cls.kinds = files()
        paths = []
        for name, (data, _) in cls.kinds.items():
            p = tmp / f"{name}.wav"
            p.write_bytes(data)
            paths.append(str(p))
        bundle = tmp / "wav.cjs"
        ui_bundle.bundle("src/lib/audio/wav.ts", bundle)
        (tmp / "new.js").write_text(NEW)
        (tmp / "old.js").write_text(OLD)
        run = lambda *args: json.loads(subprocess.run(["node", *args], capture_output=True, text=True, check=True).stdout)
        cls.new = run(str(tmp / "new.js"), str(bundle), *paths)
        cls.old = run(str(tmp / "old.js"), *paths)

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def test_every_kind_reads_the_sine_within_its_step(self):
        for name, (_, step) in self.kinds.items():
            with self.subTest(name):
                read = self.new[name]
                self.assertIsNotNone(read, f"{name} was refused")
                err = worst_error(read, step)
                self.assertIsNotNone(err, name)
                self.assertLessEqual(err, 1.5, f"{name}: off by {err:.2f} steps")
                self.assertEqual(RATE, read["rate"], name)

    def test_stereo_gives_the_first_channel_and_names_two(self):
        read = self.new["extensible_stereo"]
        self.assertEqual(2, read["channels"])
        self.assertEqual(CYCLE, len(read["samples"]))  # one value a frame, not two

    def test_the_cycle_a_wavetable_file_names_is_read(self):
        self.assertEqual(64, self.new["odd_chunk_clm"]["cycle"])
        self.assertIsNone(self.new["pcm16"]["cycle"])

    def test_the_importer_as_it_was_reads_most_of_them_wrong(self):
        wrong = []
        for name, (_, step) in self.kinds.items():
            err = worst_error(self.old[name], step)
            if err is None or err > 1.5 or len(self.old[name]["samples"]) != CYCLE:
                wrong.append(name)
        # It read 16-bit mono (and nothing with an odd chunk before the data) right only.
        self.assertGreaterEqual(len(wrong), 6, f"wrong with the old importer: {wrong}")
        self.assertNotIn("pcm16", wrong)


if __name__ == "__main__":
    unittest.main()
