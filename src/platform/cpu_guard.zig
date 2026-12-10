const std = @import("std");
const probe = @import("cpu_probe.zig");

// ── The start guard of the standalone (#546) ──────────────────────────
// The engine is built for x86-64-v3. On a CPU without it the first AVX2
// instruction ends the program with SIGILL and no word of why. This object
// is built for the baseline x86-64 and stands in .init_array: the C library
// runs it before main, before any code built for v3 runs. Not in the
// plugin: a plugin must not end its host (cpu_check.zig is its guard).

fn guard() callconv(.c) void {
    const what = probe.lacking() orelse return;
    probe.tell("worldsynth", what, ". Build for it with: zig build -Dcpu=native\n");
    std.os.linux.exit_group(1);
}

export const worldsynth_cpu_guard linksection(".init_array") = &guard;
