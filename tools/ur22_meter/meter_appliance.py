#!/usr/bin/env python3
"""Levels of the two inputs of the audio interface, ten times a second.

Runs on the machine the interface is plugged into. Records with arecord and
prints one JSON line per 100 ms to stdout: peak and RMS level of each input
in dBFS and whether it clipped. The audio itself goes nowhere.

    python3 meter_appliance.py [ALSA device, default hw:UR22]
"""
import json
import subprocess
import sys
import time

import numpy as np

RATE = 48000
WINDOW_FRAMES = RATE // 10
BYTES_PER_FRAME = 6  # two channels of S24_3LE
FULL_SCALE = float(1 << 23)
FLOOR_DB = -140.0


def decibel(value: float) -> float:
    return round(20.0 * float(np.log10(value)), 3) if value > 10.0 ** (FLOOR_DB / 20.0) else FLOOR_DB


def main() -> int:
    device = sys.argv[1] if len(sys.argv) > 1 else "hw:UR22"
    recorder = subprocess.Popen(
        ["arecord", "-D", device, "-f", "S24_3LE", "-c", "2", "-r", str(RATE), "-t", "raw", "-q"],
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        while True:
            block = recorder.stdout.read(WINDOW_FRAMES * BYTES_PER_FRAME)
            if len(block) < WINDOW_FRAMES * BYTES_PER_FRAME:
                reason = recorder.stderr.read().decode(errors="replace").strip()
                print(json.dumps({"error": reason or "the recording ended"}), flush=True)
                return 1
            raw = np.frombuffer(block, dtype=np.uint8).reshape(-1, 2, 3).astype(np.int32)
            samples = raw[..., 0] | (raw[..., 1] << 8) | (raw[..., 2] << 16)
            samples = np.where(samples >= 1 << 23, samples - (1 << 24), samples) / FULL_SCALE
            peak = np.max(np.abs(samples), axis=0)
            rms = np.sqrt(np.mean(np.square(samples), axis=0))
            print(json.dumps({
                "t": round(time.time(), 3),
                "peak_db": [decibel(float(peak[0])), decibel(float(peak[1]))],
                "rms_db": [decibel(float(rms[0])), decibel(float(rms[1]))],
                "clipped": [bool(peak[0] >= 0.999), bool(peak[1] >= 0.999)],
            }), flush=True)
    except (KeyboardInterrupt, BrokenPipeError):
        return 0
    finally:
        recorder.terminate()


if __name__ == "__main__":
    sys.exit(main())
