#!/usr/bin/env python3
"""No field of a part read through `engine.parts[i].field`.

In a debug build Zig compiles `x.parts[i].field`, where it is read and not
written, as "load the whole part, then take the field". A part is megabytes
(its delay lines): twice such a line put 5 to 15 MB on the stack and the
test died at the first line of the function (WP-499). Read through a
pointer: `const part = &x.parts[i];` or `x.part_at(i).field`.

  scripts/check-part-copies.py      exit 1 and the lines, if there are any
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
# `parts[...]` followed by a field, and not behind `&` (a pointer is taken).
COPY = re.compile(r"(?<![&\w.])(?:[A-Za-z_]\w*\.)+parts\[[^\]]*\]\s*\.\s*[A-Za-z_]")


def offences(text: str) -> list[tuple[int, str]]:
    found = []
    for number, line in enumerate(text.split("\n"), 1):
        code = line.split("//", 1)[0]
        if COPY.search(code):
            found.append((number, line.strip()))
    return found


def main() -> int:
    bad = []
    for path in sorted((ROOT / "src").rglob("*.zig")):
        for number, line in offences(path.read_text()):
            bad.append(f"{path.relative_to(ROOT)}:{number}: {line}")
    for line in bad:
        print(line)
    if bad:
        print(f"{len(bad)} line(s) read a part by value; take a pointer (&x.parts[i]) or x.part_at(i)")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
