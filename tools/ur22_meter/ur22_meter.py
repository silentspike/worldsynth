#!/usr/bin/env python3
"""Feed the level page (index.html) with the input levels of the audio interface.

Starts meter_appliance.py on the machine with the interface (over ssh) and
writes every reading to levels.json next to the page, which the page polls.
The audio stays on that machine; only the numbers come over.

    python3 tools/ur22_meter/ur22_meter.py [--host SSH_HOST] [--device hw:UR22]

Then open tools/ur22_meter/index.html through the web server that serves
this directory, with the address of the engine and its token (#536); the
script prints the whole address:  ...?ws=ws://HOST:9090&token=…
Stop with Ctrl-C. The interface can only be recorded once at a time: a
second meter, or a meter while a test suite records the loopback, ends at
once and says so.
"""
import argparse
import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
DEFAULT_OUT = HERE / "levels.json"


def write_atomically(path: Path, text: str) -> None:
    scratch = path.with_suffix(".json.tmp")
    scratch.write_text(text)
    os.replace(scratch, path)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sys.path.insert(0, str(HERE.parents[1]))
    from audio_ears.core import site
    parser.add_argument("--host", default=site.APPLIANCE_NAME, help="ssh host of the machine with the interface (private/site.env)")
    parser.add_argument("--device", default="hw:UR22", help="ALSA capture device there")
    parser.add_argument("--out", type=Path, default=DEFAULT_OUT, help="file the page reads")
    parser.add_argument("--engine", default=f"{site.APPLIANCE_ENGINE_HOST}:9090", help="host:port of the engine's WebSocket")
    args = parser.parse_args()

    # The page needs the engine's token in its address (#536). It is not
    # written next to the page: this directory is served to the network.
    sys.path.insert(0, str(HERE.parents[1]))
    from audio_ears.core.engine_token import engine_token
    engine_host = args.engine.split(":")[0]
    try:
        token = engine_token(engine_host)
        print(f"open: http://localhost:8000/tools/ur22_meter/?ws=ws://{args.engine}&token={token}  (the repository served on port 8000)", file=sys.stderr)
    except RuntimeError as problem:
        print(f"the page will not reach the engine: {problem}", file=sys.stderr)

    # Ended by a signal, leave as after Ctrl-C: the page is told that the
    # meter has stopped.
    def stop(*_):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, stop)

    script = (HERE / "meter_appliance.py").read_bytes()
    # The script goes over as the program text, so nothing has to be
    # installed there. -u: every line at once, not when a buffer is full.
    remote = subprocess.Popen(
        ["ssh", "-o", "BatchMode=yes", args.host, "python3", "-u", "-c",
         "'import sys; exec(sys.stdin.buffer.read(%d))'" % len(script), args.device],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    remote.stdin.write(script)
    remote.stdin.flush()
    print(f"reading {args.device} on {args.host}, writing {args.out}", file=sys.stderr)
    sequence = 0
    # The file belongs to whoever delivers readings. A second meter that
    # cannot record must leave it to the first.
    owns_file = False
    try:
        for line in remote.stdout:
            try:
                reading = json.loads(line)
            except json.JSONDecodeError:
                continue
            if "error" in reading:
                if "busy" in reading["error"].lower():
                    print(f"{args.device} on {args.host} is already being recorded: a meter is running "
                          "(then the page has its readings and nothing needs starting), or a test suite "
                          "is measuring (then wait for it).", file=sys.stderr)
                    return 2
                print(f"the recording failed: {reading['error']}", file=sys.stderr)
                write_atomically(args.out, json.dumps({"error": reading["error"], "written": time.time()}))
                return 1
            owns_file = True
            sequence += 1
            reading["sequence"] = sequence
            reading["written"] = round(time.time(), 3)
            write_atomically(args.out, json.dumps(reading))
        problem = remote.stderr.read().decode(errors="replace").strip()
        print(f"the connection ended: {problem}", file=sys.stderr)
        write_atomically(args.out, json.dumps({"error": problem or "the connection ended", "written": time.time()}))
        return 1
    except KeyboardInterrupt:
        return 0
    finally:
        remote.terminate()
        if owns_file:
            write_atomically(args.out, json.dumps({"error": "the meter is not running", "written": time.time()}))


if __name__ == "__main__":
    sys.exit(main())
