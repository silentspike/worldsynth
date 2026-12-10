const probe = @import("cpu_probe.zig");

// ── The guard of the plugin (#546) ────────────────────────────────────
// The plugin is built for x86-64-v3. A host that loads it on a CPU without
// it would die of SIGILL at the first AVX2 instruction, and take the
// user's project with it. This object is built for the baseline x86-64 and
// linked into the plugin; `clap_entry.init` asks it first and, on such a
// CPU, says no: the host does not load the plugin and goes on. The message
// is written here, by baseline code: what the plugin would print with is
// built for v3. Unlike the standalone's guard nothing stands in
// .init_array: a plugin must not end its host.

/// True when the CPU lacks part of x86-64-v3; the reason is on stderr then.
fn refusesPlugin() callconv(.c) bool {
    const what = probe.lacking() orelse return false;
    probe.tell("worldsynth.clap", what, ". The plugin does not load; a build for this CPU: zig build plugin -Dcpu=native\n");
    return true;
}

// Hidden: linked into the plugin, not exported from it (a host sees only
// clap_entry).
comptime {
    @export(&refusesPlugin, .{ .name = "worldsynth_cpu_refuses_plugin", .visibility = .hidden });
}
