const std = @import("std");
const builtin = @import("builtin");
const clap_plugin = @import("clap_plugin.zig");
const clap_ports = @import("clap_ports.zig");
const clap_process = @import("clap_process.zig");
const Engine = @import("../engine/engine.zig").Engine;
const OutputBuses = @import("../engine/engine.zig").OutputBuses;
const BLOCK_SIZE = @import("../engine/engine.zig").BLOCK_SIZE;
const OUTPUT_BUS_COUNT = @import("../engine/engine.zig").OUTPUT_BUS_COUNT;

// ── CLAP Multi-Out 9 Ports (WP-087) ────────────────────────────────
// 1 Main + 8 Aux stereo outputs. The engine makes all nine
// (OutputBuses); a layer goes to the output its `layer_output` names, with
// its chain, level and place, if the host takes that output (#537). This
// module adds the CLAP layer: port enumeration + multi-out render.

// ── Constants ───────────────────────────────────────────────────────

pub const AUDIO_OUTPUT_COUNT: u32 = 9;

const port_names = [AUDIO_OUTPUT_COUNT][*:0]const u8{
    "Main",
    "Aux 1",
    "Aux 2",
    "Aux 3",
    "Aux 4",
    "Aux 5",
    "Aux 6",
    "Aux 7",
    "Aux 8",
};

// ── Port Info Helper ────────────────────────────────────────────────

pub fn get_audio_port_info(index: u32, info: *clap_ports.clap_audio_port_info_t) bool {
    if (index >= AUDIO_OUTPUT_COUNT) return false;

    info.* = std.mem.zeroes(clap_ports.clap_audio_port_info_t);
    info.id = index;
    info.channel_count = 2;
    info.port_type = @as([*:0]const u8, "stereo");
    info.in_place_pair = clap_ports.CLAP_INVALID_ID;

    if (index == 0) {
        info.flags = clap_ports.CLAP_AUDIO_PORT_IS_MAIN;
    } else {
        info.flags = 0;
    }

    clap_plugin.copy_name(&info.name, std.mem.span(port_names[index]));
    return true;
}

// ── Multi-Out Render ────────────────────────────────────────────────

/// What the plugin gives its host: the sample as the engine made it. The
/// plugin is transparent, the host has the level (#468); only what is no number is taken out. The main bus used to go
/// through a curve at the sample rate here (x * (27 + x^2) / (27 + 9 x^2)):
/// it bent every note, 0.16 dB and a third partial 47 dB down for a single
/// voice of today, and folded back what it made above half the sample rate.
pub inline fn pass_on(x: f32) f32 {
    return if (std.math.isFinite(x)) x else 0.0;
}

/// Render a sub-block into multiple CLAP audio outputs.
/// Calls engine.process_multi() per BLOCK_SIZE chunk, then copies
/// all active buses into the corresponding CLAP audio_outputs.
/// The main bus goes out as the engine makes it (pass_on).
pub fn render_sub_block_multi(
    engine: *Engine,
    outputs: [*]clap_process.clap_audio_buffer_t,
    output_count: u32,
    start: u32,
    end: u32,
) void {
    const bus_count: u32 = @min(output_count, OUTPUT_BUS_COUNT);
    // A layer goes to its output only if the host takes that output (#537).
    engine.set_outputs_in_use(bus_count);
    var pos = start;

    while (pos < end) {
        const remaining = end - pos;
        const chunk: u32 = @intCast(@min(remaining, BLOCK_SIZE));

        engine.process_multi(&engine.output_buses, chunk);

        // Copy engine buses into CLAP output buffers
        for (0..bus_count) |bus_idx| {
            const buf = outputs[bus_idx];
            if (buf.channel_count < 2) continue;
            const data32 = buf.data32 orelse continue;
            const out_l: [*]f32 = data32[0];
            const out_r: [*]f32 = data32[1];

            if (bus_idx == 0) {
                // Main bus: as the engine makes it (see pass_on).
                for (0..chunk) |i| {
                    out_l[pos + i] = pass_on(engine.output_buses.buses[0][0][i]);
                    out_r[pos + i] = pass_on(engine.output_buses.buses[0][1][i]);
                }
            } else {
                // Aux buses: linear (DAW handles mixing)
                for (0..chunk) |i| {
                    out_l[pos + i] = engine.output_buses.buses[bus_idx][0][i];
                    out_r[pos + i] = engine.output_buses.buses[bus_idx][1][i];
                }
            }
        }

        pos += chunk;
    }
}

// ── Tests ───────────────────────────────────────────────────────────

test "AC-1: AUDIO_OUTPUT_COUNT is 9" {
    try std.testing.expectEqual(@as(u32, 9), AUDIO_OUTPUT_COUNT);
}

test "AC-2: port 0 is Main, is_main, stereo" {
    var info: clap_ports.clap_audio_port_info_t = undefined;
    try std.testing.expect(get_audio_port_info(0, &info));
    try std.testing.expectEqual(@as(u32, 0), info.id);
    try std.testing.expectEqual(@as(u32, 2), info.channel_count);
    try std.testing.expectEqual(clap_ports.CLAP_AUDIO_PORT_IS_MAIN, info.flags);
    try std.testing.expectEqualStrings("Main", std.mem.sliceTo(&info.name, 0));
}

test "AC-3: ports 1-8 are Aux, not main" {
    for (1..AUDIO_OUTPUT_COUNT) |i| {
        var info: clap_ports.clap_audio_port_info_t = undefined;
        try std.testing.expect(get_audio_port_info(@intCast(i), &info));
        try std.testing.expectEqual(@as(u32, @intCast(i)), info.id);
        try std.testing.expectEqual(@as(u32, 0), info.flags); // not main
        try std.testing.expectEqual(@as(u32, 2), info.channel_count);
    }
}

test "AC-N1: port index >= 9 returns false" {
    var info: clap_ports.clap_audio_port_info_t = undefined;
    try std.testing.expect(!get_audio_port_info(9, &info));
    try std.testing.expect(!get_audio_port_info(100, &info));
}

test "AC-4: multi-out render routes layer to correct bus" {
    const engine = try Engine.create(std.testing.allocator, 44100.0);
    defer engine.destroy(std.testing.allocator);

    // Layer A to the main output, layer B to Aux 2 (#537: a parameter of the layer)
    engine.layer_state(0).set_param(.layer_output, 0.0);
    engine.layer_state(1).set_param(.layer_output, 2.0);

    // Set saw waveform for audible output
    const param = @import("../engine/param.zig");
    engine.param_state.set_param(.osc1_engine, 1.0);

    // Activate voice on layer 0
    engine.voice_manager.note_on(69, 127, 0, -1);

    // Prepare 2 output buffers (Main + Aux 2)
    var out_bufs: [3]clap_process.clap_audio_buffer_t = undefined;
    var l_bufs: [3][BLOCK_SIZE]f32 = undefined;
    var r_bufs: [3][BLOCK_SIZE]f32 = undefined;
    var l_ptrs: [3][2][*]f32 = undefined;

    for (0..3) |b| {
        @memset(&l_bufs[b], 0.0);
        @memset(&r_bufs[b], 0.0);
        l_ptrs[b] = .{ @ptrCast(&l_bufs[b]), @ptrCast(&r_bufs[b]) };
        out_bufs[b] = .{
            .data32 = @ptrCast(&l_ptrs[b]),
            .data64 = null,
            .channel_count = 2,
            .latency = 0,
            .constant_mask = 0,
        };
    }

    render_sub_block_multi(engine, &out_bufs, 3, 0, BLOCK_SIZE);

    // Bus 0 (Main) should have audio (layer 0 → bus 0)
    var main_has_audio = false;
    for (l_bufs[0]) |s| {
        if (s != 0.0) {
            main_has_audio = true;
            break;
        }
    }
    try std.testing.expect(main_has_audio);

    // Bus 2 (Aux 2) should be silent (no voice on layer 1)
    for (l_bufs[2]) |s| {
        try std.testing.expectEqual(@as(f32, 0.0), s);
    }

    _ = param;
}

test "AC-4b: a layer routed to an aux bus sounds there and not on main (#538, B13)" {
    // AC-4 played no voice on the layer it routed to the aux bus and asked
    // that bus to be silent: the aux path was never taken, and a router that
    // sent everything to main passed.
    const engine = try Engine.create(std.testing.allocator, 44100.0);
    defer engine.destroy(std.testing.allocator);
    engine.layer_state(0).set_param(.layer_output, 2.0);
    engine.param_state.set_param(.osc1_engine, 1.0);
    engine.voice_manager.note_on(69, 127, 0, -1);

    var out_bufs: [3]clap_process.clap_audio_buffer_t = undefined;
    var l_bufs: [3][BLOCK_SIZE]f32 = undefined;
    var r_bufs: [3][BLOCK_SIZE]f32 = undefined;
    var l_ptrs: [3][2][*]f32 = undefined;
    for (0..3) |b| {
        @memset(&l_bufs[b], 0.0);
        @memset(&r_bufs[b], 0.0);
        l_ptrs[b] = .{ @ptrCast(&l_bufs[b]), @ptrCast(&r_bufs[b]) };
        out_bufs[b] = .{
            .data32 = @ptrCast(&l_ptrs[b]),
            .data64 = null,
            .channel_count = 2,
            .latency = 0,
            .constant_mask = 0,
        };
    }
    render_sub_block_multi(engine, &out_bufs, 3, 0, BLOCK_SIZE);

    var aux_energy: f64 = 0.0;
    for (l_bufs[2], r_bufs[2]) |l, r| aux_energy += @as(f64, l) * l + @as(f64, r) * r;
    try std.testing.expect(aux_energy > 1e-4);
    for (l_bufs[0], r_bufs[0]) |l, r| {
        try std.testing.expect(@abs(l) < 1e-9 and @abs(r) < 1e-9);
    }
}

test "AC-5: inactive buses produce silence" {
    const engine = try Engine.create(std.testing.allocator, 44100.0);
    defer engine.destroy(std.testing.allocator);

    // No voices active — all buses should be silent
    var out_bufs: [AUDIO_OUTPUT_COUNT]clap_process.clap_audio_buffer_t = undefined;
    var l_bufs: [AUDIO_OUTPUT_COUNT][BLOCK_SIZE]f32 = undefined;
    var r_bufs: [AUDIO_OUTPUT_COUNT][BLOCK_SIZE]f32 = undefined;
    var ptrs: [AUDIO_OUTPUT_COUNT][2][*]f32 = undefined;

    for (0..AUDIO_OUTPUT_COUNT) |b| {
        @memset(&l_bufs[b], 0.0);
        @memset(&r_bufs[b], 0.0);
        ptrs[b] = .{ @ptrCast(&l_bufs[b]), @ptrCast(&r_bufs[b]) };
        out_bufs[b] = .{
            .data32 = @ptrCast(&ptrs[b]),
            .data64 = null,
            .channel_count = 2,
            .latency = 0,
            .constant_mask = 0,
        };
    }

    render_sub_block_multi(engine, &out_bufs, AUDIO_OUTPUT_COUNT, 0, BLOCK_SIZE);

    for (0..AUDIO_OUTPUT_COUNT) |b| {
        for (l_bufs[b]) |s| {
            try std.testing.expectEqual(@as(f32, 0.0), s);
        }
        for (r_bufs[b]) |s| {
            try std.testing.expectEqual(@as(f32, 0.0), s);
        }
    }
}

// ── Benchmarks ──────────────────────────────────────────────────────

/// What it costs to serve `ports` output ports instead of the main port
/// alone, per block of 128 with one voice sounding.
///
/// The limits of WP-087 are set on this overhead ("< 300ns Overhead" for
/// 1 main + 2 aux, "< 800ns Overhead" for 1 main + 8 aux, against the
/// baseline "1 Main Stereo, 0 Aux"). These tests used to compare the whole
/// render of the block with those limits; one voice alone takes ten times
/// as long and has a budget of its own (engine.zig, 5000 ns).
///
/// Baseline and routed blocks alternate in short runs, so that a change in
/// the state of the machine hits both alike.
fn multi_out_overhead_ns(comptime ports: usize, strict: bool) !u64 {
    const engine = try Engine.create(std.testing.allocator, 44100.0);
    defer engine.destroy(std.testing.allocator);

    engine.param_state.set_param(.osc1_engine, 1.0);
    engine.voice_manager.note_on(69, 127, 0, -1);

    var out_bufs: [ports]clap_process.clap_audio_buffer_t = undefined;
    var l_bufs: [ports][BLOCK_SIZE]f32 = undefined;
    var r_bufs: [ports][BLOCK_SIZE]f32 = undefined;
    var ptrs: [ports][2][*]f32 = undefined;
    for (0..ports) |b| {
        @memset(&l_bufs[b], 0.0);
        @memset(&r_bufs[b], 0.0);
        ptrs[b] = .{ @ptrCast(&l_bufs[b]), @ptrCast(&r_bufs[b]) };
        out_bufs[b] = .{
            .data32 = @ptrCast(&ptrs[b]),
            .data64 = null,
            .channel_count = 2,
            .latency = 0,
            .constant_mask = 0,
        };
    }

    const warmup: usize = if (strict) 2000 else 100;
    for (0..warmup) |_| render_sub_block_multi(engine, &out_bufs, ports, 0, BLOCK_SIZE);

    const rounds: usize = if (strict) 400 else 20;
    const per_round: usize = if (strict) 500 else 50;
    var base_ns: u64 = 0;
    var routed_ns: u64 = 0;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..rounds) |_| {
        timer.reset();
        for (0..per_round) |_| {
            render_sub_block_multi(engine, &out_bufs, 1, 0, BLOCK_SIZE);
            std.mem.doNotOptimizeAway(&l_bufs);
        }
        base_ns += timer.read();
        timer.reset();
        for (0..per_round) |_| {
            render_sub_block_multi(engine, &out_bufs, ports, 0, BLOCK_SIZE);
            std.mem.doNotOptimizeAway(&l_bufs);
        }
        routed_ns += timer.read();
    }
    return (routed_ns -| base_ns) / (rounds * per_round);
}

test "benchmark: multi-out render 2 aux" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const ns = try multi_out_overhead_ns(3, strict);
    const budget: u64 = if (builtin.mode == .Debug) 500_000 else 300;
    const pass = ns < budget;
    std.debug.print("\n[WP-087] multi-out 2 aux: {}ns (budget: {}ns, mode={s}) {s}\n", .{
        ns, budget, @tagName(builtin.mode), if (pass) "PASS" else "<<< FAIL >>>",
    });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: multi-out render 8 aux" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const ns = try multi_out_overhead_ns(9, strict);
    const budget: u64 = if (builtin.mode == .Debug) 1_000_000 else 800;
    const pass = ns < budget;
    std.debug.print("\n[WP-087] multi-out 8 aux: {}ns (budget: {}ns, mode={s}) {s}\n", .{
        ns, budget, @tagName(builtin.mode), if (pass) "PASS" else "<<< FAIL >>>",
    });
    if (strict) try std.testing.expect(pass);
}

test "a layer on an aux output the host does not take stays on the main one (#537)" {
    const engine = try Engine.create(std.testing.allocator, 44100.0);
    defer engine.destroy(std.testing.allocator);
    engine.layer_state(0).set_param(.layer_output, 5.0);
    engine.param_state.set_param(.osc1_engine, 1.0);
    engine.voice_manager.note_on(69, 127, 0, -1);
    // The host takes the main output and Aux 1 and 2 only.
    var out_bufs: [3]clap_process.clap_audio_buffer_t = undefined;
    var l_bufs: [3][BLOCK_SIZE]f32 = undefined;
    var r_bufs: [3][BLOCK_SIZE]f32 = undefined;
    var l_ptrs: [3][2][*]f32 = undefined;
    for (0..3) |b| {
        @memset(&l_bufs[b], 0.0);
        @memset(&r_bufs[b], 0.0);
        l_ptrs[b] = .{ @ptrCast(&l_bufs[b]), @ptrCast(&r_bufs[b]) };
        out_bufs[b] = .{ .data32 = @ptrCast(&l_ptrs[b]), .data64 = null, .channel_count = 2, .latency = 0, .constant_mask = 0 };
    }
    render_sub_block_multi(engine, &out_bufs, 3, 0, BLOCK_SIZE);
    var main_energy: f64 = 0.0;
    for (l_bufs[0], r_bufs[0]) |l, r| main_energy += @as(f64, l) * l + @as(f64, r) * r;
    try std.testing.expect(main_energy > 1e-4);
    for (1..3) |b| {
        for (l_bufs[b], r_bufs[b]) |l, r| try std.testing.expect(l == 0.0 and r == 0.0);
    }
}
