#!/usr/bin/env python3
"""What the audio thread can reach must not wait and must not be heavy.

Reads the call graph out of binaries built without inlining (Debug builds of
the tests and of the program) and walks it from the functions the host or the
driver calls on the audio thread. Reported is every way from there to

  * a system call (a lock that can wait, a file, a log line, memory),
  * a spin loop (the `pause` instruction: it waits for another thread),
  * a function of a shared library that is not plain arithmetic,
  * a function whose own comment says it runs off the audio thread: a
    sentence or clause that begins "off the audio thread" above the `fn`.

  scripts/check-audio-thread.py zig-out/bin/test zig-out/bin/worldsynth
  scripts/check-audio-thread.py --self-test    # it finds what it looks for

Not seen: calls through a function pointer (their number is printed; what the
drivers call that way is an entry of its own), the ALSA thread's own loop (it
waits for the card and writes to it; what it calls for sound is an entry), and
work that is heavy without saying so. Exit 0 clean, 1 with a finding, 2 when
the check itself has nothing to stand on (an entry missing, no comment found,
a function it reaches without a size).

A function ends where its symbol says. A Debug build has gaps between its
functions that hold whatever was there before (old code, line tables, text);
objdump reads them as instructions of the function before.
"""
import collections
import pathlib
import re
import subprocess
import sys

# Where the audio thread comes in. Each has to be in one of the binaries: a
# renamed entry must not turn the check blind.
ENTRIES = [
    r"engine\.engine\.Engine\.process",
    r"engine\.engine\.Engine\.reset_processing",
    r"io\.clap_process\.plugin_process",
    r"io\.clap_plugin\.plugin_reset",
    r"io\.clap_plugin\.plugin_start_processing",
    r"io\.clap_plugin\.plugin_stop_processing",
    r"io\.clap_params\.params_flush",
    r"io\.jack\..*processCallback",
    r"io\.pipewire\..*processCallback",
    # The program's own, which JACK, PipeWire and ALSA call through pointers.
    # A raw MIDI port's reader has a thread of its own and may wait:
    # main.readerMidiCallback is none.
    r"main\.audioCallback",
    r"main\.jackMidiCallback",
    r"main\.record_period",
]
# Ways that are right, caller to callee, each with its reason.
ALLOWED = [
    (r"dsp\.mip_tables\.init", r"once\.", "Engine.init has filled the tables; here it is one atomic read"),
    (r"io\.clap_params\.params_flush", r"engine\.param\.ParamState\.set_param", "only while the plugin is not active: flush is then on the main thread"),
    (r"io\.clap_params\.PluginValues\.value", r"engine\.param\.ParamState\.latest_value", "the same: with an engine EngineValues is read"),
    (r"engine\.engine\.Engine\.take_wavetable", r"engine\.tables_ready\.hold", "only while the host renders offline (clap.render): then a block waits for its tables, up to a limit"),
    (r"engine\.param\.ParamState\.try_set_\w+", r"Thread\.Mutex\.(tryLock|unlock)", "tryLock never waits, unlock at most wakes the one who does"),
]
# The way to a crash message is not a way the audio thread takes.
CRASH = re.compile(r"panic|assertFailed|^debug\.|^builtin\.|integerOverflow|outOfBounds|^start\.")
# Arithmetic and memory of the C library: no lock, no system call. The clock
# is read in user space (vDSO).
PLAIN = re.compile(r"^(mem(cpy|move|set|cmp)|str(len|cmp|ncmp)|f?(sin|cos|tan|exp|exp2|log|log2|log10|pow|sqrt|floor|ceil|round|trunc|fmod|hypot|atan2?|a?sinh?|a?cosh?|tanh)f?|clock_gettime)$")
OFF = re.compile(r"(?:^|[.;:] )off the audio thread", re.I)

# This program's own functions; everything else is the library.
OURS = re.compile(r"(dsp|engine|io|platform|presets|main)\.")

HEAD = re.compile(r"^([0-9a-f]+) <(.+)>:$")
SYMBOL = re.compile(r"^([0-9a-f]+) ([0-9a-f]+) \S (.+)$")
COUNTS = ("\tcall", "\tjmp", "\tsyscall", "\tpause")
CALL = re.compile(r"\t(call|jmp)q?\s+(?:[0-9a-f]+ <(.+)>|(\*.*))$")


def sizes(lines):
    """The size of every function, by its address and name, out of `nm -S`."""
    return {(int(m[1], 16), m[3]): int(m[2], 16) for line in lines if (m := SYMBOL.match(line.rstrip("\n")))}


def graph(lines, size):
    """Per function: whom it calls, and what it does itself, up to its end.
    With them the functions whose end is not known, and how many instructions
    that would have counted stand behind the end of one."""
    calls, does, pointers, cur = collections.defaultdict(set), collections.defaultdict(set), collections.Counter(), None
    endless, left, end = set(), 0, 0
    for line in lines:
        line = line.rstrip("\n")
        if line[:1] in "0123456789abcdef" and (m := HEAD.match(line)):
            cur = m[2]
            calls[cur]
            start = int(m[1], 16)
            if not (own := size.get((start, cur), 0)):
                endless.add(cur)
            end = start + own
        elif cur is None:
            continue
        elif not any(sign in line for sign in COUNTS):
            continue
        elif int(line.split(":", 1)[0], 16) >= end:
            left += 1
        elif "\tcall" in line or "\tjmp" in line:
            if not (m := CALL.search(line)):
                continue
            kind, to, through = m.groups()
            if to and re.search(r"\+0x[0-9a-f]+$", to):
                continue  # a jump within a function
            if to and to.endswith("@plt"):
                does[cur].add(("calls", to[:-4].split("@")[0]))
            elif to and to != cur:
                calls[cur].add(to)
            elif through and kind == "call":
                if m2 := re.search(r"<(\w+)@", line):
                    does[cur].add(("calls", m2[1]))
                else:
                    pointers[cur] += 1
        elif "\tsyscall" in line:
            does[cur].add(("enters the kernel", ""))
        elif "\tpause" in line:
            does[cur].add(("spins", ""))
    return calls, does, pointers, endless, left


def off_thread(root):
    """The functions whose comment says they run off the audio thread, as
    patterns over the names in the binary, with where each stands."""
    out = []
    for path in sorted(pathlib.Path(root, "src").rglob("*.zig")):
        module = ".".join(path.relative_to(pathlib.Path(root, "src")).with_suffix("").parts)
        comment, scopes = [], []
        for n, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            text = line.strip()
            depth = len(line) - len(line.lstrip())
            if text.startswith("///"):
                comment.append(text[3:].strip())
                continue
            if text:
                scopes = [s for s in scopes if s[0] < depth]
            if m := re.match(r"(?:pub )?const (\w+) = (?:extern |packed )?(?:struct|union|enum)\b", text):
                scopes.append((depth, m[1]))
            if (m := re.match(r"(?:pub |export |inline |noinline )*fn (\w+)", text)) and OFF.search(" ".join(comment)):
                # A generic's name carries its arguments in between.
                name = r"\.(?:.*\.)?".join(re.escape(p) for p in [module, *(s[1] for s in scopes), m[1]])
                out.append((re.compile(rf"^{name}(__anon_\d+)?$"), f"{path.relative_to(root)}:{n}"))
            comment = []
    return out


def allowed(f, to):
    return any(re.fullmatch(a, f) and re.match(b, to) for a, b, _ in ALLOWED)


def findings(calls, does, off, entries):
    """Every function of ours the audio thread reaches that does what must
    not be there, itself or through a library, with the way to it."""
    roots = [f for f in calls for e in entries if re.fullmatch(e, f)]
    came, queue, out = {r: None for r in roots}, collections.deque(roots), []

    def itself(f):
        return [f"{what} {name}".strip() for what, name in sorted(does.get(f, ())) if not (name and PLAIN.match(name))]

    def through(to):  # the first thing wrong below a library function
        seen, ahead = {to}, collections.deque([(to,)])
        while ahead:
            way = ahead.popleft()
            if bad := itself(way[-1]):
                return way, bad[0]
            for c in sorted(calls.get(way[-1], ())):
                if c not in seen and not CRASH.search(c) and not OURS.match(c):
                    seen.add(c)
                    ahead.append((*way, c))
        return None

    def way_to(f):
        p = []
        while f is not None:
            p.append(f)
            f = came[f]
        return p[::-1]

    while queue:
        f = queue.popleft()
        if mark := next((w for pat, w in off if pat.match(f)), None):
            out.append((way_to(f), f"its comment says off the audio thread ({mark})"))
            continue
        out += [(way_to(f), bad) for bad in itself(f) if OURS.match(f)]
        for to in sorted(calls.get(f, ())):
            if CRASH.search(to) or allowed(f, to):
                continue
            if OURS.match(f) and not OURS.match(to) and (hit := through(to)):
                out.append((way_to(f) + list(hit[0]), hit[1]))
            if to not in came:
                came[to] = f
                queue.append(to)
    return out, came


def check(lines, size, off, entries):
    calls, does, pointers, endless, left = graph(lines, size)
    missing = [e for e in entries if not any(re.fullmatch(e, f) for f in calls)]
    found, came = findings(calls, does, off, entries)
    return found, missing, came, sum(pointers[f] for f in came), sum(any(p.match(f) for f in calls) for p, _ in off), endless & set(came), left


def self_test():
    end = "the end"  # of a function; what follows it was left there

    def listing(body):
        lines, size = [], []
        for n, (f, ins) in enumerate(body.items(), 1):
            own = ins.index(end) if end in ins else len(ins) + 1
            lines += [f"{n:x}000 <{f}>:", *(f"    {n:x}{i:03x}:\t{x}" for i, x in enumerate(x for x in ins if x != end))]
            size.append(f"{n:x}000 {own:016x} t {f}")
        return lines, sizes(size)

    off = [(re.compile(r"^dsp\.taps\.design(__anon_\d+)?$"), "src/dsp/taps.zig:1")]
    entry = [r"engine\.process"]
    lock = {"Thread.Mutex.lock": ["syscall"]}
    quiet = {
        "engine.process": ["call   20 <dsp.run>", "call   30 <debug.panic>"],
        "dsp.run": ["call   40 <sinf@plt>", "jmp    12 <dsp.run+0x8>"],
        "debug.panic": ["syscall"],
    }
    cases = [
        ("nothing wrong", {}, 0),
        ("a system call two calls down", {"dsp.run": ["call   50 <Thread.Mutex.lock>"], **lock}, 1),
        ("two places with one lock", {"dsp.run": ["call   50 <Thread.Mutex.lock>", "call   55 <dsp.more>"], "dsp.more": ["call   50 <Thread.Mutex.lock>"], **lock}, 2),
        ("a spin loop", {"dsp.run": ["pause"]}, 1),
        ("memory from the C library", {"dsp.run": ["call   60 <malloc@plt>"]}, 1),
        ("what its comment keeps off the thread", {"dsp.run": ["call   70 <dsp.taps.design__anon_7>"], "dsp.taps.design__anon_7": []}, 1),
        ("a tail call", {"dsp.run": ["jmp    80 <io.log>"], "io.log": ["syscall"]}, 1),
        ("a system call nobody reaches", {"io.log": ["syscall"]}, 0),
        ("what stands behind the end of a function", {"dsp.run": ["ret", end, "syscall", "pause", "call   50 <Thread.Mutex.lock>"], **lock}, 0),
        ("a system call before that end", {"dsp.run": ["syscall", end, "ret"]}, 1),
        ("a call before that end", {"dsp.run": ["ret", "call   50 <Thread.Mutex.lock>", end, "syscall"], **lock}, 1),
    ]
    bad = 0
    for name, more, want in cases:
        got = len(check(*listing({**quiet, **more}), off, entry)[0])
        bad += got != want
        print(f"{'ok  ' if got == want else 'FAIL'} {name}: {got} of {want}")
    if not check(*listing(quiet), off, [r"engine\.gone"])[1]:
        bad += 1
        print("FAIL an entry that is gone is not noticed")
    lines, size = listing(quiet)
    if check(lines, {k: v for k, v in size.items() if k[1] != "dsp.run"}, off, entry)[5] != {"dsp.run"}:
        bad += 1
        print("FAIL a function without a size is not noticed")
    print(f"check-audio-thread: self-test, {len(cases) + 2 - bad} passed; {bad} failed")
    return bad != 0


def main():
    if sys.argv[1:] == ["--self-test"]:
        return self_test()
    if len(sys.argv) < 2 or sys.argv[1].startswith("-"):
        print(__doc__)
        return 2
    off = off_thread(pathlib.Path(__file__).resolve().parent.parent)
    absent, seen, known, pointers, endless, left = set(ENTRIES), set(), 0, 0, set(), 0
    found = {}
    for binary in sys.argv[1:]:
        names = subprocess.run(["nm", "-S", "--defined-only", binary], stdout=subprocess.PIPE, text=True, errors="replace")
        if names.returncode:
            print(f"check-audio-thread: nm could not read {binary}")
            return 2
        with subprocess.Popen(["objdump", "-d", "--no-show-raw-insn", "-j", ".text", binary], stdout=subprocess.PIPE, text=True, errors="replace") as p:
            ways, missing, came, through, marked, unsized, behind = check(p.stdout, sizes(names.stdout.splitlines()), off, ENTRIES)
        if p.returncode:
            print(f"check-audio-thread: objdump could not read {binary}")
            return 2
        absent &= set(missing)
        seen |= set(came)
        known, pointers = max(known, marked), pointers + through
        endless, left = endless | unsized, left + behind
        for way, why in ways:  # the same place in two binaries is one finding
            found.setdefault((next(f for f in reversed(way) if OURS.match(f)), why), way)
    if absent or not known or endless:
        print(f"check-audio-thread: nothing to stand on: entries missing {sorted(absent)}, marked functions in the binaries {known}, functions without a size {sorted(endless)[:5]}")
        return 2
    for (place, why), way in found.items():
        print(f"FAIL {place}: {why}\n     " + "\n       > ".join(way))
    print(f"check-audio-thread: {len(seen)} functions reached from {len(ENTRIES)} entries, {known} marked functions known, {pointers} calls through pointers not followed, {left} that only stand in the gaps between functions left out, {len(found)} finding(s)")
    return bool(found)


if __name__ == "__main__":
    sys.exit(main())
