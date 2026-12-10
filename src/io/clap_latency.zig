const std = @import("std");
const builtin = @import("builtin");
const clap_plugin = @import("clap_plugin.zig");

// ── CLAP Latency/PDC (WP-084) ───────────────────────────────────
// Plugin Delay Compensation. Reports current latency to host so it
// can compensate other tracks. Latency is dynamic: 0 samples without
// Neural Engine, 128 samples (1 block) with Neural Engine.
// host.request_restart() is called when latency changes.

// ── Extension ID ────────────────────────────────────────────────

pub const CLAP_EXT_LATENCY: [*:0]const u8 = "clap.latency";

// ── Extension Type ──────────────────────────────────────────────

pub const clap_plugin_latency_t = extern struct {
    get: *const fn (*const clap_plugin.clap_plugin_t) callconv(.c) u32,
};

// ── Extension Instance ──────────────────────────────────────────

pub const ext_latency = clap_plugin_latency_t{ .get = latency_get };

// ── Implementation ──────────────────────────────────────────────

fn latency_get(plugin: *const clap_plugin.clap_plugin_t) callconv(.c) u32 {
    const synth = clap_plugin.get_synth(plugin) orelse return 0;
    return synth.latency_samples;
}

/// Update plugin latency and notify host if changed.
/// Called when engine configuration changes (e.g. Neural Engine on/off).
pub fn set_latency(synth: *clap_plugin.SynthPlugin, new_latency: u32) void {
    if (synth.latency_samples == new_latency) return;
    synth.latency_samples = new_latency;
    if (synth.host.request_restart) |restart| {
        restart(synth.host);
    }
}

// ── Tests ────────────────────────────────────────────────────────

fn make_test_synth(host: *const clap_plugin.clap_host_t) clap_plugin.SynthPlugin {
    var synth: clap_plugin.SynthPlugin = undefined;
    synth.plugin = .{
        .desc = &clap_plugin.plugin_descriptor,
        .plugin_data = &synth,
        .init = null,
        .destroy = null,
        .activate = null,
        .deactivate = null,
        .start_processing = null,
        .stop_processing = null,
        .reset = null,
        .process = null,
        .get_extension = null,
        .on_main_thread = null,
    };
    synth.host = host;
    synth.engine = null;
    synth.sample_rate = 44100.0;
    synth.is_processing = false;
    synth.latency_samples = 0;
    return synth;
}

const silent_host = clap_plugin.clap_host_t{
    .clap_version = clap_plugin.CLAP_VERSION,
    .host_data = null,
    .name = "TestHost",
    .vendor = "Test",
    .url = "",
    .version = "1.0",
    .get_extension = null,
    .request_restart = null,
    .request_process = null,
    .request_callback = null,
};

test "AC-1: default latency is 0" {
    var synth = make_test_synth(&silent_host);
    // plugin_data must point to synth for get_synth to work
    synth.plugin.plugin_data = &synth;
    try std.testing.expectEqual(@as(u32, 0), latency_get(&synth.plugin));
}

test "AC-1: latency_samples 128 returns 128" {
    var synth = make_test_synth(&silent_host);
    synth.plugin.plugin_data = &synth;
    synth.latency_samples = 128;
    try std.testing.expectEqual(@as(u32, 128), latency_get(&synth.plugin));
}

test "AC-2: set_latency triggers host.request_restart" {
    // Use host_data to track restart calls
    var restart_count: u32 = 0;

    const counting_host = clap_plugin.clap_host_t{
        .clap_version = clap_plugin.CLAP_VERSION,
        .host_data = @ptrCast(&restart_count),
        .name = "TestHost",
        .vendor = "Test",
        .url = "",
        .version = "1.0",
        .get_extension = null,
        .request_restart = struct {
            fn restart(h: *const clap_plugin.clap_host_t) callconv(.c) void {
                const count: *u32 = @ptrCast(@alignCast(h.host_data.?));
                count.* += 1;
            }
        }.restart,
        .request_process = null,
        .request_callback = null,
    };

    var synth = make_test_synth(&counting_host);
    synth.plugin.plugin_data = &synth;

    // Set latency 0→128 → restart called
    set_latency(&synth, 128);
    try std.testing.expectEqual(@as(u32, 1), restart_count);
    try std.testing.expectEqual(@as(u32, 128), synth.latency_samples);

    // Set same latency → NOT called (no change)
    set_latency(&synth, 128);
    try std.testing.expectEqual(@as(u32, 1), restart_count);

    // Set latency 128→0 → restart called again
    set_latency(&synth, 0);
    try std.testing.expectEqual(@as(u32, 2), restart_count);
    try std.testing.expectEqual(@as(u32, 0), synth.latency_samples);
}

test "AC-N1: no crash without host latency support" {
    // Host without request_restart callback
    var synth = make_test_synth(&silent_host);
    synth.plugin.plugin_data = &synth;

    // Should not crash even though host.request_restart is null
    set_latency(&synth, 128);
    try std.testing.expectEqual(@as(u32, 128), synth.latency_samples);

    set_latency(&synth, 0);
    try std.testing.expectEqual(@as(u32, 0), synth.latency_samples);
}

test "latency_get returns 0 without plugin" {
    var dummy = clap_plugin.clap_plugin_t{
        .desc = &clap_plugin.plugin_descriptor,
        .plugin_data = null,
        .init = null,
        .destroy = null,
        .activate = null,
        .deactivate = null,
        .start_processing = null,
        .stop_processing = null,
        .reset = null,
        .process = null,
        .get_extension = null,
        .on_main_thread = null,
    };
    try std.testing.expectEqual(@as(u32, 0), latency_get(&dummy));
}

// ── Benchmarks ──────────────────────────────────────────────────

test "benchmark: latency_get performance" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var synth = make_test_synth(&silent_host);
    synth.plugin.plugin_data = &synth;
    synth.latency_samples = 128;

    // Warmup
    const warmup: usize = if (strict) 5000 else 500;
    for (0..warmup) |_| {
        std.mem.doNotOptimizeAway(latency_get(&synth.plugin));
    }

    const iterations: u64 = if (strict) 1_000_000 else 10_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        std.mem.doNotOptimizeAway(latency_get(&synth.plugin));
    }
    const ns = timer.read() / iterations;

    const budget: u64 = if (builtin.mode == .Debug) 50_000 else 500;
    const pass = ns < budget;
    std.debug.print("\n[WP-084] latency_get: {}ns (budget: {}ns, mode={s}) {s}\n", .{
        ns, budget, @tagName(builtin.mode), if (pass) "PASS" else "<<< FAIL >>>",
    });
    if (strict) try std.testing.expect(pass);
}
