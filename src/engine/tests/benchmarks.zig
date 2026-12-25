//! The engine's tests: the benchmarks of the engine.
//! Moved out of engine.zig unchanged (2026-11-26): a file for each part of
//! the engine, so that work on different parts does not meet at the end of
//! one file. A new test goes into the file of its part.
//!
//! The block benchmarks print `median: …ns, p99: …ns, max: …ns,
//! blocks: N` of the same single blocks, N the window: in an optimized
//! build 1000 blocks, timed after 100 blocks of warmup and 10 more timed
//! blocks that are dropped as warmup; in a debug build 5 blocks, none
//! dropped.

const builtin = @import("builtin");
const param = @import("../param.zig");
const std = @import("std");
const voice = @import("../../dsp/voice.zig");

const engine_zig = @import("../engine.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;
const OUTPUT_BUS_COUNT = engine_zig.OUTPUT_BUS_COUNT;
const OutputBuses = engine_zig.OutputBuses;

const test_support = @import("support.zig");
const BC6_NOTES = test_support.BC6_NOTES;
const bc6_setup = test_support.bc6_setup;
const create_test_engine = test_support.create_test_engine;
const destroy_test_engine = test_support.destroy_test_engine;
const set_layer = test_support.set_layer;
const setup_bench_engine = test_support.setup_bench_engine;
const BlockTimes = test_support.BlockTimes;
const block_times = test_support.block_times;

test "benchmark: delay and reverb cleared as they come to rest" {
    // The one thing the audio thread does when an effect is switched off
    // that is not per sample: two megabytes of delay line and the lines of
    // the reverb are set to zero.
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.prepare_realtime();
    if (!eng.part_at(0).fx_made) eng.make_fx(eng.part_at(0));
    const rounds: u64 = if (strict) 200 else 5;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..rounds) |_| {
        eng.part_at(0).delay_stereo.clear();
        eng.part_at(0).reverb.clear();
    }
    const ns = timer.read() / rounds;
    // Twice what the audio appliance measured (61.5 us, three runs within
    // 0.2 us): 4 % of the 2.9 ms of a block, once per switching off.
    const budget: u64 = if (strict) 125_000 else 50_000_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-044] delay and reverb cleared: {}ns (budget: {}ns) {s}\n", .{ ns, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

/// Blocks timed one by one in a benchmark: enough that the P99 is a
/// percentile (the 990th of 1000 sorted blocks) and not the longest block,
/// as it is of the five blocks a debug build still times.
const BENCH_BLOCKS: usize = if (builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall) 1000 else 5;
/// Timed blocks dropped as warmup before the BENCH_BLOCKS that count: 10 in
/// an optimized build, none of the five of a debug build.
const BENCH_DROPPED: usize = if (builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall) 10 else 0;

/// The median, P99 and longest of BENCH_BLOCKS single blocks after a warmup
/// (the BENCH_DROPPED timed blocks before them do not count).
fn bench_engine_process(eng: *Engine) BlockTimes {
    var out_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var out_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;

    // Warmup
    for (0..100) |_| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
    }

    var times: [BENCH_DROPPED + BENCH_BLOCKS]u64 = undefined;
    for (&times) |*t| {
        var timer = std.time.Timer.start() catch {
            t.* = 0;
            continue;
        };
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        t.* = timer.read();
        std.mem.doNotOptimizeAway(&out_l);
        std.mem.doNotOptimizeAway(&out_r);
    }
    return block_times(&times, BENCH_DROPPED);
}

test "benchmark: engine.process, the block in which 64 low voices through a comb get a second side" {
    // Each voice takes what its comb holds along, 16 KB a side.
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    const p = &eng.param_state;
    p.set_param(.osc1_engine, 1.0);
    p.set_param(.filter_type, 2.0);
    p.set_param(.filter_resonance, 0.7);
    p.set_param(.env_sustain, 1.0);
    p.set_param(.env_release, 0.001);
    p.set_param(.osc3_level, 0.5);
    p.set_param(.osc3_uni_spread, 1.0);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    var times: [3][60]u64 = undefined;
    for (0..times[0].len) |round| {
        // New voices: one that had two sides keeps them until its note ends.
        p.set_param(.osc3_uni_count, 1.0);
        for (24..88) |key| eng.handle_midi_event(&[_]u8{ 0x80, @intCast(key), 0 });
        var waited: usize = 0;
        while (eng.voice_manager.active_count() > 0 and waited < 1000) : (waited += 1) eng.process(&l, &r, BLOCK_SIZE);
        for (24..88) |key| eng.handle_midi_event(&[_]u8{ 0x90, @intCast(key), 100 });
        for (0..8) |_| eng.process(&l, &r, BLOCK_SIZE);
        try std.testing.expectEqual(@as(usize, 64), eng.voice_manager.active_count());
        for (&times, 0..) |*t, block| {
            if (block == 1) p.set_param(.osc3_uni_count, 2.0);
            var timer = try std.time.Timer.start();
            eng.process(&l, &r, BLOCK_SIZE);
            t[round] = timer.read();
            std.mem.doNotOptimizeAway(&l);
        }
    }
    // Cold caches: none is dropped, the median and the longest of 60.
    for (&times) |*t| std.mem.sort(u64, t, {}, std.sort.asc(u64));
    std.debug.print("\n  engine.process, 64 low voices through a comb, median and longest of 60\n", .{});
    for (times, [_][]const u8{ "one side", "the block in which the second comes", "the block after it" }) |t, what| std.debug.print("    {s}: {d} ns, {d} ns\n", .{ what, t[30], t[59] });
    // The P99 of a block is at most 2.0 ms, whatever is played.
    const bound_ns: u64 = if (builtin.mode == .Debug) 2_000_000 * 100 else 2_000_000;
    try std.testing.expect(times[1][59] <= bound_ns);
}

fn setup_multi_out_bench_engine(layer_voice_counts: []const u8, layer_bus_targets: []const u8) !*Engine {
    const eng = try create_test_engine();

    eng.set_outputs_in_use(OUTPUT_BUS_COUNT);
    for (0..@min(layer_bus_targets.len, voice.MAX_LAYERS)) |layer_idx| {
        set_layer(eng, layer_idx, .layer_output, @floatFromInt(layer_bus_targets[layer_idx]));
    }

    var next_note: u7 = 36;
    for (0..@min(layer_voice_counts.len, voice.MAX_LAYERS)) |layer_idx| {
        for (0..layer_voice_counts[layer_idx]) |_| {
            eng.voice_manager.note_on(next_note, 100, @intCast(layer_idx), -1);
            next_note +%= 1;
        }
    }

    return eng;
}

const RoutingOverhead = struct { base_ns: u64, routed_ns: u64, overhead_ns: i64 };

/// What routing costs on top of a block: the two engines are measured in
/// turns, a few blocks each, and the result is the median of the differences
/// of the turns. Five single blocks of one engine and then five of the
/// other, as before, put every disturbance of one of the ten blocks into the
/// difference: 781 ns and 2388 ns were read for an overhead of about 100 ns.
/// The engine that goes first changes from turn to turn, and a difference
/// below zero stays one: both do the same work but for the routing.
fn bench_routing_overhead(base_eng: *Engine, routed_eng: *Engine) RoutingOverhead {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var output_buses: OutputBuses = .{};
    for (0..100) |_| {
        base_eng.process_multi(&output_buses, BLOCK_SIZE);
        routed_eng.process_multi(&output_buses, BLOCK_SIZE);
    }

    const rounds: usize = if (strict) 301 else 11;
    const per_round: usize = if (strict) 20 else 2;
    var base: [301]u64 = undefined;
    var routed: [301]u64 = undefined;
    var differences: [301]i64 = undefined;
    var timer = std.time.Timer.start() catch return .{ .base_ns = 0, .routed_ns = 0, .overhead_ns = 0 };
    for (0..rounds) |round| {
        for (0..2) |turn| {
            const is_base = (round + turn) % 2 == 0;
            const eng = if (is_base) base_eng else routed_eng;
            timer.reset();
            for (0..per_round) |_| eng.process_multi(&output_buses, BLOCK_SIZE);
            (if (is_base) &base else &routed)[round] = timer.read() / per_round;
            std.mem.doNotOptimizeAway(&output_buses);
        }
        differences[round] = @as(i64, @intCast(routed[round])) - @as(i64, @intCast(base[round]));
    }
    std.mem.sortUnstable(u64, base[0..rounds], {}, std.sort.asc(u64));
    std.mem.sortUnstable(u64, routed[0..rounds], {}, std.sort.asc(u64));
    std.mem.sortUnstable(i64, differences[0..rounds], {}, std.sort.asc(i64));
    return .{ .base_ns = base[rounds / 2], .routed_ns = routed[rounds / 2], .overhead_ns = differences[rounds / 2] };
}

fn bench_output_buses_add_to_aux() u64 {
    var output_buses: OutputBuses = .{};
    var left: [BLOCK_SIZE]f32 = undefined;
    var right: [BLOCK_SIZE]f32 = undefined;
    for (0..BLOCK_SIZE) |i| {
        left[i] = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(BLOCK_SIZE));
        right[i] = -left[i];
    }

    const iterations = 256;
    const runs = 5;
    var times: [runs]u64 = undefined;
    for (&times) |*t| {
        output_buses.clear_all();
        var timer = std.time.Timer.start() catch {
            t.* = 0;
            continue;
        };
        for (0..iterations) |_| {
            output_buses.add_to_bus(1, &left, &right);
        }
        t.* = timer.read() / iterations;
        std.mem.doNotOptimizeAway(&output_buses);
    }

    std.mem.sortUnstable(u64, &times, {}, std.sort.asc(u64));
    return times[runs / 2];
}

fn bench_output_buses_clear_all() u64 {
    var output_buses: OutputBuses = .{};
    const iterations = 256;
    const runs = 5;
    var times: [runs]u64 = undefined;

    for (&times) |*t| {
        var timer = std.time.Timer.start() catch {
            t.* = 0;
            continue;
        };
        for (0..iterations) |_| {
            for (0..OUTPUT_BUS_COUNT) |bus_idx| {
                output_buses.buses[bus_idx][0][0] = 1.0;
                output_buses.buses[bus_idx][1][BLOCK_SIZE - 1] = -1.0;
            }
            output_buses.clear_all();
        }
        t.* = timer.read() / iterations;
        std.mem.doNotOptimizeAway(&output_buses);
    }

    std.mem.sortUnstable(u64, &times, {}, std.sort.asc(u64));
    return times[runs / 2];
}

fn routing_threshold_ns(release_threshold: u64) u64 {
    return if (builtin.mode == .Debug) release_threshold * 100 else release_threshold;
}

/// The routing budgets hold for the optimized build. A debug build prints
/// its numbers and is not judged by them: the overhead is the difference of
/// two measurements of half a millisecond each, and that difference missed
/// the hundredfold debug threshold on the CI runner (59 us) and on the build
/// host (43 us) while the optimized build measures 0.1 us.
const routing_budget_enforced = builtin.mode != .Debug;

// ── Benchmarks ───────────────────────────────────────────────────────

test "benchmark: engine.process 1 voice" {
    const eng = try setup_bench_engine(1);
    defer destroy_test_engine(eng);

    const block = bench_engine_process(eng);
    const median_ns = block.median_ns;
    const threshold: f64 = if (@import("builtin").mode == .Debug) 500000.0 else 5000.0;

    std.debug.print("\n  [WP-020] engine.process 1 voice, 128 samples\n", .{});
    std.debug.print("    {f}\n", .{block});
    std.debug.print("    Threshold: < {d:.0}ns (Issue #22: < 5000ns, angepasst: Laptop-Varianz)\n", .{threshold});

    try std.testing.expect(@as(f64, @floatFromInt(median_ns)) < threshold);
}

test "benchmark: engine.process 8 voices, an LFO through the matrix on the cutoff (#532)" {
    const eng = try setup_bench_engine(8);
    defer destroy_test_engine(eng);
    // LFO 1 (source 0) to the cutoff (target 0): the coefficients follow it
    // sample by sample, as on the LFO's own route to the cutoff.
    eng.param_state.set_param(.lfo_rate, 2.0);
    eng.param_state.set_param(.lfo_depth, 1.0);
    const slot0 = param.MOD_MATRIX_BASE;
    eng.param_state.set_param(@enumFromInt(slot0), 0.0);
    eng.param_state.set_param(@enumFromInt(slot0 + 1), 0.0);
    eng.param_state.set_param(@enumFromInt(slot0 + 2), 0.5);

    const block = bench_engine_process(eng);
    const median_ns = block.median_ns;
    const threshold: f64 = if (@import("builtin").mode == .Debug) 3000000.0 else 30000.0;
    std.debug.print("\n  [#532] engine.process 8 voices, LFO through the matrix on the cutoff\n", .{});
    std.debug.print("    {f}\n", .{block});
    try std.testing.expect(@as(f64, @floatFromInt(median_ns)) < threshold);
}

test "benchmark: engine.process 8 voices" {
    const eng = try setup_bench_engine(8);
    defer destroy_test_engine(eng);

    const block = bench_engine_process(eng);
    const median_ns = block.median_ns;
    const threshold: f64 = if (@import("builtin").mode == .Debug) 3000000.0 else 30000.0;

    std.debug.print("\n  [WP-020] engine.process 8 voices, 128 samples\n", .{});
    std.debug.print("    {f}\n", .{block});
    std.debug.print("    Threshold: < {d:.0}ns (Issue #22: < 30000ns, angepasst: Laptop-Varianz)\n", .{threshold});

    try std.testing.expect(@as(f64, @floatFromInt(median_ns)) < threshold);
}

test "benchmark: engine.process 8 voices, the master EQ Analog with four bands in use (#483)" {
    const eng = try setup_bench_engine(8);
    defer destroy_test_engine(eng);
    // Analog: the bands at twice the rate between the EQ's 95-tap FIR filters.
    eng.param_state.set_param(.eq_design, 1.0);
    eng.param_state.set_param(.eq_band_0_gain, 3.0);
    eng.param_state.set_param(.eq_band_2_gain, -2.0);
    eng.param_state.set_param(.eq_band_4_gain, 6.0);
    eng.param_state.set_param(.eq_band_7_gain, -3.0);
    const block = bench_engine_process(eng);
    const median_ns = block.median_ns;
    const threshold: f64 = if (@import("builtin").mode == .Debug) 3000000.0 else 30000.0;
    std.debug.print("\n  [#483] engine.process 8 voices, the master EQ Analog with four bands in use\n", .{});
    std.debug.print("    {f}\n", .{block});
    try std.testing.expect(@as(f64, @floatFromInt(median_ns)) < threshold);
}

// What a voice has of its own (#541): its cutoff, coefficients and pitch
// sample by sample. The budgets are those of the voices without: what the
// new paths cost has to fit in them.

test "benchmark: engine.process 8 voices, each its filter envelope (#541)" {
    const eng = try setup_bench_engine(8);
    defer destroy_test_engine(eng);
    // A long decay to half: the envelope moves the cutoff of every voice in every sample.
    eng.param_state.set_param(.fenv_amount, 4.0);
    eng.param_state.set_param(.fenv_decay, 5.0);
    eng.param_state.set_param(.fenv_sustain, 0.5);
    const block = bench_engine_process(eng);
    const median_ns = block.median_ns;
    const threshold: f64 = if (@import("builtin").mode == .Debug) 3000000.0 else 30000.0;
    std.debug.print("\n  [#541] engine.process 8 voices, each its filter envelope\n", .{});
    std.debug.print("    {f}\n", .{block});
    try std.testing.expect(@as(f64, @floatFromInt(median_ns)) < threshold);
}

test "benchmark: engine.process 8 voices, velocity to the cutoff of each voice (#541)" {
    const eng = try setup_bench_engine(8);
    defer destroy_test_engine(eng);
    // Velocity → cutoff: a cutoff of each voice's own, the same for the block.
    const slot0 = param.MOD_MATRIX_BASE;
    eng.param_state.set_param(@enumFromInt(slot0), 4.0);
    eng.param_state.set_param(@enumFromInt(slot0 + 1), 0.0);
    eng.param_state.set_param(@enumFromInt(slot0 + 2), 2.0);
    const block = bench_engine_process(eng);
    const median_ns = block.median_ns;
    const threshold: f64 = if (@import("builtin").mode == .Debug) 3000000.0 else 30000.0;
    std.debug.print("\n  [#541] engine.process 8 voices, velocity to the cutoff of each voice\n", .{});
    std.debug.print("    {f}\n", .{block});
    try std.testing.expect(@as(f64, @floatFromInt(median_ns)) < threshold);
}

test "benchmark: engine.process 8 voices, the mod envelope on the pitch of each voice (#541)" {
    const eng = try setup_bench_engine(8);
    defer destroy_test_engine(eng);
    // Mod envelope → pitch: each voice its own pitch ramp in every sample.
    eng.param_state.set_param(.menv_decay, 5.0);
    eng.param_state.set_param(.menv_sustain, 0.5);
    const slot0 = param.MOD_MATRIX_BASE;
    eng.param_state.set_param(@enumFromInt(slot0), 15.0);
    eng.param_state.set_param(@enumFromInt(slot0 + 1), 2.0);
    eng.param_state.set_param(@enumFromInt(slot0 + 2), 1.0);
    const block = bench_engine_process(eng);
    const median_ns = block.median_ns;
    const threshold: f64 = if (@import("builtin").mode == .Debug) 3000000.0 else 30000.0;
    std.debug.print("\n  [#541] engine.process 8 voices, the mod envelope on the pitch of each voice\n", .{});
    std.debug.print("    {f}\n", .{block});
    try std.testing.expect(@as(f64, @floatFromInt(median_ns)) < threshold);
}

test "benchmark: engine.process 8 voices, MSEG 1 of each voice on its pitch (#540)" {
    const eng = try setup_bench_engine(8);
    defer destroy_test_engine(eng);
    // The default triangle over 2 s: each voice renders its MSEG in every
    // sample and has its own pitch ramp. The budget is that of the voices
    // without (#541's): the MSEG has to fit in it.
    eng.param_state.set_param(.mseg1_time, 2.0);
    const slot0 = param.MOD_MATRIX_BASE;
    eng.param_state.set_param(@enumFromInt(slot0), 19.0);
    eng.param_state.set_param(@enumFromInt(slot0 + 1), 2.0);
    eng.param_state.set_param(@enumFromInt(slot0 + 2), 0.5);
    const block = bench_engine_process(eng);
    const median_ns = block.median_ns;
    const threshold: f64 = if (@import("builtin").mode == .Debug) 3000000.0 else 30000.0;
    std.debug.print("\n  [#540] engine.process 8 voices, MSEG 1 of each voice on its pitch\n", .{});
    std.debug.print("    {f}\n", .{block});
    try std.testing.expect(@as(f64, @floatFromInt(median_ns)) < threshold);
}

test "benchmark: engine.process 8 voices, the step sequencer with a lock on every step (#540)" {
    const eng = try setup_bench_engine(8);
    defer destroy_test_engine(eng);
    // Sixteenths with a lock of the cutoff on every step, over the 8 voices
    // the bench holds: the cost of the stretches the sequencer cuts and of
    // a parameter written in place on each trig.
    var p = @import("../../dsp/sequencer.zig").Pattern{};
    p.length = 16;
    for (0..16) |i| {
        p.steps[i] = .{ .trig = 2 };
        p.locks[i] = .{ .step = @intCast(i), .param = @intFromEnum(param.ParamID.filter_cutoff), .value = 500.0 + 100.0 * @as(f32, @floatFromInt(i)) };
    }
    p.lock_count = 16;
    _ = eng.set_seq_pattern(0, 0, p);
    eng.param_state.set_param(.seq_on, 1.0);
    eng.param_state.set_param(.seq_play, 1.0);
    const block = bench_engine_process(eng);
    const median_ns = block.median_ns;
    const threshold: f64 = if (@import("builtin").mode == .Debug) 3000000.0 else 30000.0;
    std.debug.print("\n  [#540] engine.process 8 voices, the step sequencer with a lock on every step\n", .{});
    std.debug.print("    {f}\n", .{block});
    try std.testing.expect(@as(f64, @floatFromInt(median_ns)) < threshold);
}

test "benchmark: engine.process 64 voices, each its filter envelope (#541)" {
    const eng = try setup_bench_engine(64);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.fenv_amount, 4.0);
    eng.param_state.set_param(.fenv_decay, 5.0);
    eng.param_state.set_param(.fenv_sustain, 0.5);
    const block = bench_engine_process(eng);
    const median_ns = block.median_ns;
    const threshold: f64 = if (@import("builtin").mode == .Debug) 25000000.0 else 250000.0;
    std.debug.print("\n  [#541] engine.process 64 voices, each its filter envelope\n", .{});
    std.debug.print("    {f}\n", .{block});
    try std.testing.expect(@as(f64, @floatFromInt(median_ns)) < threshold);
}

test "benchmark: engine.process 32 voices" {
    const eng = try setup_bench_engine(32);
    defer destroy_test_engine(eng);

    const block = bench_engine_process(eng);
    const median_ns = block.median_ns;
    const threshold: f64 = if (@import("builtin").mode == .Debug) 12000000.0 else 120000.0;

    std.debug.print("\n  [WP-020] engine.process 32 voices, 128 samples\n", .{});
    std.debug.print("    {f}\n", .{block});
    std.debug.print("    Threshold: < {d:.0}ns (Issue #22: < 120000ns, angepasst: Laptop-Varianz)\n", .{threshold});

    try std.testing.expect(@as(f64, @floatFromInt(median_ns)) < threshold);
}

test "benchmark: engine.process 64 voices" {
    const eng = try setup_bench_engine(64);
    defer destroy_test_engine(eng);

    const block = bench_engine_process(eng);
    const median_ns = block.median_ns;
    const threshold: f64 = if (@import("builtin").mode == .Debug) 25000000.0 else 250000.0;

    std.debug.print("\n  [WP-020] engine.process 64 voices, 128 samples\n", .{});
    std.debug.print("    {f}\n", .{block});
    std.debug.print("    Threshold: < {d:.0}ns (Issue #22: < 250000ns, angepasst: Laptop-Varianz)\n", .{threshold});

    try std.testing.expect(@as(f64, @floatFromInt(median_ns)) < threshold);
}

test "benchmark: engine.process 64 voices, unison 16 on three oscillators" {
    // The largest plain unison there is, 3072 saws: it is meant to take less
    // than 15 % of a block of 128 samples at 44.1 kHz (435 us), its P99 less
    // than 2 ms. It does not yet, so the two numbers are printed, not asked for.
    const eng = try setup_bench_engine(64);
    defer destroy_test_engine(eng);
    const oscs = [_][3]param.ParamID{
        .{ .osc1_engine, .osc1_level, .osc1_uni_count },
        .{ .osc2_engine, .osc2_level, .osc2_uni_count },
        .{ .osc3_engine, .osc3_level, .osc3_uni_count },
    };
    for (oscs) |o| {
        eng.param_state.set_param(o[0], 1.0); // saw
        eng.param_state.set_param(o[1], 0.3);
        eng.param_state.set_param(o[2], 16.0);
    }
    const block = bench_engine_process(eng);
    const budget_ns = 1.0e9 * @as(f64, BLOCK_SIZE) / 44_100.0;
    std.debug.print("\n  engine.process 64 voices, unison 16 on three oscillators, 128 samples at 44.1 kHz\n", .{});
    std.debug.print("    {f}\n", .{block});
    std.debug.print("    {d:.1} % of the block (aim: 15 %, P99 under 2000000ns)\n", .{100.0 * @as(f64, @floatFromInt(block.median_ns)) / budget_ns});
    try std.testing.expect(block.median_ns > 0);
}

test "benchmark: warps bend and clip on three oscillators, unison 16, 16 voices (#544)" {
    // The case of the analysis: every oscillator a saw with 16 unison
    // voices, a bend of the phase and a clip of the wave, 16 notes.
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    const oscs = [_][7]param.ParamID{
        .{ .osc1_engine, .osc1_level, .osc1_uni_count, .osc1_warp1_mode, .osc1_warp1_amount, .osc1_warp2_mode, .osc1_warp2_amount },
        .{ .osc2_engine, .osc2_level, .osc2_uni_count, .osc2_warp1_mode, .osc2_warp1_amount, .osc2_warp2_mode, .osc2_warp2_amount },
        .{ .osc3_engine, .osc3_level, .osc3_uni_count, .osc3_warp1_mode, .osc3_warp1_amount, .osc3_warp2_mode, .osc3_warp2_amount },
    };
    for (oscs) |o| {
        eng.param_state.set_param(o[0], 1.0); // saw
        eng.param_state.set_param(o[1], 0.3);
        eng.param_state.set_param(o[2], 16.0);
        eng.param_state.set_param(o[3], 1.0); // bend +
        eng.param_state.set_param(o[4], 0.5);
        eng.param_state.set_param(o[5], 8.0); // clip
        eng.param_state.set_param(o[6], 0.5);
    }
    for (0..16) |i| eng.handle_midi_event(&[_]u8{ 0x90, @intCast(48 + i), 100 });
    const block = bench_engine_process(eng);
    const median_ns = block.median_ns;
    // Under 30 % of a block of 128 at 48 kHz (2.67 ms), #544 AC-B1.
    const threshold: f64 = if (@import("builtin").mode == .Debug) 400000000.0 else 800000.0;
    std.debug.print("\n  [#544] warps bend + clip, 3 oscillators x unison 16, 16 voices, 128 samples\n", .{});
    std.debug.print("    {f}\n", .{block});
    std.debug.print("    Threshold: < {d:.0}ns\n", .{threshold});
    try std.testing.expect(@as(f64, @floatFromInt(median_ns)) < threshold);
}

test "benchmark: a fast LFO on the cutoff and the pitch, three oscillators, 64 voices and 16 of unison 16" {
    // The LFO through two slots of the matrix, at 8 Hz as every build had it
    // (a ramp a block) and at 2 kHz (its own value at each sample).
    for ([_]struct { notes: usize, voices: f64 }{ .{ .notes = 64, .voices = 1.0 }, .{ .notes = 16, .voices = 16.0 } }) |case| {
        for ([_]f64{ 0.0, 1.0 }) |audio| {
            const eng = try create_test_engine();
            defer destroy_test_engine(eng);
            for ([_]param.ParamID{ .osc1_engine, .osc2_engine, .osc3_engine }) |id| eng.param_state.set_param(id, 1.0); // saw
            for ([_]param.ParamID{ .osc1_level, .osc2_level, .osc3_level }) |id| eng.param_state.set_param(id, 0.3);
            for ([_]param.ParamID{ .osc1_uni_count, .osc2_uni_count, .osc3_uni_count }) |id| eng.param_state.set_param(id, case.voices);
            eng.param_state.set_param(.filter_cutoff, 1000.0);
            eng.param_state.set_param(.lfo_rate, 8.0);
            eng.param_state.set_param(.lfo_depth, 1.0);
            eng.param_state.set_param(.lfo_audio, audio);
            for ([_]f64{ 0.0, 2.0 }, 0..) |target, slot| {
                const base = param.MOD_MATRIX_BASE + slot * param.MOD_MATRIX_SLOT_STRIDE;
                eng.param_state.set_param(@enumFromInt(base), 0.0); // LFO 1
                eng.param_state.set_param(@enumFromInt(base + 1), target);
                eng.param_state.set_param(@enumFromInt(base + 2), 0.5);
            }
            for (0..case.notes) |i| eng.handle_midi_event(&[_]u8{ 0x90, @intCast(36 + i), 100 });
            const block = bench_engine_process(eng);
            std.debug.print("\n  [LFO] {d} voices x 3 oscillators x unison {d:.0}, LFO {s}: {f}\n", .{ case.notes, case.voices, if (audio > 0.0) "2 kHz" else "8 Hz", block });
            // The budget of a block: P99 under 2.0 ms.
            if (@import("builtin").mode != .Debug) try std.testing.expect(block.p99_ns < 2_000_000);
        }
    }
}

test "benchmark: the case of #544 taken apart: unison 16 without warps, and one oscillator alone (#544)" {
    // Where the time of the case of #544 goes (rule: measure the parts
    // before changing the whole). The same three oscillators of 16 voices,
    // 16 notes, once without the warps (the tables, the unison, the voice),
    // once with oscillator 1 alone, warped.
    const oscs = [_][7]param.ParamID{
        .{ .osc1_engine, .osc1_level, .osc1_uni_count, .osc1_warp1_mode, .osc1_warp1_amount, .osc1_warp2_mode, .osc1_warp2_amount },
        .{ .osc2_engine, .osc2_level, .osc2_uni_count, .osc2_warp1_mode, .osc2_warp1_amount, .osc2_warp2_mode, .osc2_warp2_amount },
        .{ .osc3_engine, .osc3_level, .osc3_uni_count, .osc3_warp1_mode, .osc3_warp1_amount, .osc3_warp2_mode, .osc3_warp2_amount },
    };
    const Case = struct { name: []const u8, oscillators: usize, warped: bool };
    for ([_]Case{
        .{ .name = "3 oscillators x unison 16, no warps", .oscillators = 3, .warped = false },
        .{ .name = "oscillator 1 x unison 16, bend + clip", .oscillators = 1, .warped = true },
        .{ .name = "oscillator 1 x unison 16, no warps", .oscillators = 1, .warped = false },
    }) |case| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        for (oscs, 0..) |o, k| {
            eng.param_state.set_param(o[0], 1.0); // saw
            eng.param_state.set_param(o[1], if (k < case.oscillators) 0.3 else 0.0);
            eng.param_state.set_param(o[2], 16.0);
            eng.param_state.set_param(o[3], if (case.warped) 1.0 else 0.0); // bend +
            eng.param_state.set_param(o[4], 0.5);
            eng.param_state.set_param(o[5], if (case.warped) 8.0 else 0.0); // clip
            eng.param_state.set_param(o[6], 0.5);
        }
        for (0..16) |i| eng.handle_midi_event(&[_]u8{ 0x90, @intCast(48 + i), 100 });
        const block = bench_engine_process(eng);
        std.debug.print("\n  [#544] {s}, 16 voices, 128 samples\n", .{case.name});
        std.debug.print("    {f}\n", .{block});
    }
}

test "benchmark: engine.process 64 voices, three saws of unison 1, 8 and 16" {
    const strict = @import("builtin").mode != .Debug;
    for ([_]f64{ 1.0, 8.0, 16.0 }) |count| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        for ([_]param.ParamID{ .osc1_engine, .osc2_engine, .osc3_engine }) |id| eng.param_state.set_param(id, 1.0);
        for ([_]param.ParamID{ .osc1_level, .osc2_level, .osc3_level }) |id| eng.param_state.set_param(id, 0.5);
        for ([_]param.ParamID{ .osc1_uni_count, .osc2_uni_count, .osc3_uni_count }) |id| eng.param_state.set_param(id, count);
        for ([_]param.ParamID{ .osc1_uni_spread, .osc2_uni_spread, .osc3_uni_spread }) |id| eng.param_state.set_param(id, 0.8);
        eng.param_state.set_param(.env_sustain, 1.0);
        for (0..64) |key| eng.handle_midi_event(&[_]u8{ 0x90, @intCast(key), 100 });
        const block = bench_engine_process(eng);
        try std.testing.expectEqual(@as(usize, 64), eng.voice_manager.active_count());
        std.debug.print("\n  64 voices, 3 oscillators x unison {d:.0}, 128 samples\n    {f}\n", .{ count, block });
        // The budget: a block of 2.9 ms in under 2.0 ms, 99 times of 100.
        if (strict) try std.testing.expect(block.p99_ns < 2_000_000);
    }
}

test "benchmark: oscillator 1 through the oversampled warps at High and Ultra, 16 voices (#545)" {
    // A saw on oscillator 1 with a fold and a clip of the wave, oscillator 2
    // beside it, 16 notes: at High and Ultra oscillator 1 runs at twice and
    // four times the rate. #545 AC-B1: no slower than before.
    for ([_]f64{ 1.0, 2.0 }) |tier| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.quality_tier, tier);
        eng.param_state.set_param(.osc1_engine, 1.0); // saw
        eng.param_state.set_param(.osc1_level, 0.5);
        eng.param_state.set_param(.osc1_warp1_mode, 7.0); // fold
        eng.param_state.set_param(.osc1_warp1_amount, 0.5);
        eng.param_state.set_param(.osc1_warp2_mode, 8.0); // clip
        eng.param_state.set_param(.osc1_warp2_amount, 0.5);
        eng.param_state.set_param(.osc2_engine, 1.0); // saw
        eng.param_state.set_param(.osc2_level, 0.3);
        for (0..16) |i| eng.handle_midi_event(&[_]u8{ 0x90, @intCast(48 + i), 100 });
        const block = bench_engine_process(eng);
        const median_ns = block.median_ns;
        // Under 30 % of a block of 128 at 48 kHz (2.67 ms), as #544.
        const threshold: f64 = if (@import("builtin").mode == .Debug) 400000000.0 else 800000.0;
        std.debug.print("\n  [#545] oscillator 1 oversampled at {s}, fold + clip, 16 voices, 128 samples\n", .{if (tier == 1.0) "High (2x)" else "Ultra (4x)"});
        std.debug.print("    {f}\n", .{block});
        std.debug.print("    Threshold: < {d:.0}ns\n", .{threshold});
        try std.testing.expect(@as(f64, @floatFromInt(median_ns)) < threshold);
    }
}

test "benchmark: four layers of 16 voices (WP-499 AC-B1)" {
    // The patch of the 64-voice benchmark in each of four layers, each
    // layer playing 16 notes of its own: four blocks of a sound, four
    // chains, the voices split among them. Against it the same 64 voices
    // in one layer, measured here too.
    const layered = try create_test_engine();
    defer destroy_test_engine(layered);
    for (0..param.LAYER_COUNT) |layer| {
        set_layer(layered, layer, .osc1_engine, 1.0);
        set_layer(layered, layer, .layer_on, 1.0);
        set_layer(layered, layer, .layer_key_low, @floatFromInt(36 + 16 * layer));
        set_layer(layered, layer, .layer_key_high, @floatFromInt(36 + 16 * layer + 15));
    }
    var buses: OutputBuses = .{};
    layered.process_multi(&buses, BLOCK_SIZE);
    for (0..64) |i| layered.handle_midi_event(&[_]u8{ 0x90, @intCast(36 + i), 100 });
    const one = try setup_bench_engine(64);
    defer destroy_test_engine(one);
    // Every layer has its 16 voices.
    layered.process_multi(&buses, BLOCK_SIZE);
    try std.testing.expectEqual(@as(u8, 0b1111), layered.voice_manager.layers_active());
    try std.testing.expectEqual(@as(u32, 64), layered.voice_manager.active_count());

    const layered_block = bench_engine_process(layered);
    const layered_ns = layered_block.median_ns;
    const one_ns = bench_engine_process(one).median_ns;
    // The 64-voice budget (250 us) and 50 us for the blocks and chains of
    // three more layers.
    const threshold: f64 = if (@import("builtin").mode == .Debug) 30000000.0 else 300000.0;
    std.debug.print("\n  [WP-499] four layers of 16 voices, 128 samples\n", .{});
    std.debug.print("    {f} (64 voices in one layer: {d}ns)\n", .{ layered_block, one_ns });
    std.debug.print("    Threshold: < {d:.0}ns\n", .{threshold});
    try std.testing.expect(@as(f64, @floatFromInt(layered_ns)) < threshold);
}

test "benchmark: the whole pool of voices sounding" {
    // Every voice of the pool: as many layers on as it takes 128 keys to
    // fill it (each key sounds in every layer that is on). What a pool of
    // that size costs at its worst (WP-499, step 6: 256 or 512 voices).
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    const layers = voice.MAX_VOICES / 128;
    for (0..layers) |layer| {
        set_layer(eng, layer, .osc1_engine, 1.0);
        set_layer(eng, layer, .layer_on, 1.0);
    }
    var buses: OutputBuses = .{};
    eng.process_multi(&buses, BLOCK_SIZE);
    for (0..128) |key| eng.handle_midi_event(&[_]u8{ 0x90, @intCast(key), 100 });
    eng.process_multi(&buses, BLOCK_SIZE);
    const sounding = eng.voice_manager.active_count();
    const block = bench_engine_process(eng);
    const median_ns = block.median_ns;
    std.debug.print("\n  [WP-499] the whole pool: {d} voices sounding of {d}, 128 samples\n", .{ sounding, voice.MAX_VOICES });
    std.debug.print("    {f}\n", .{block});
    // Within the block of 128 samples at 44.1 kHz (2.9 ms), with room for
    // the rest of the system: the P99 budget of the project, 2 ms.
    const threshold: f64 = if (@import("builtin").mode == .Debug) 200000000.0 else 2000000.0;
    std.debug.print("    Threshold: < {d:.0}ns\n", .{threshold});
    try std.testing.expect(@as(f64, @floatFromInt(median_ns)) < threshold);
}

test "benchmark: multi-out routing overhead 1 main + 2 aux" {
    // The same layers with the same voices, all on the main output: what is
    // left between the two is the routing. (The base was one layer of four
    // voices: the difference held two more layers at work, 5.5 us since a
    // layer has a chain of its own.)
    const base_eng = try setup_multi_out_bench_engine(&[_]u8{ 2, 1, 1, 0 }, &[_]u8{ 0, 0, 0, 0 });
    defer destroy_test_engine(base_eng);
    const routed_eng = try setup_multi_out_bench_engine(&[_]u8{ 2, 1, 1, 0 }, &[_]u8{ 0, 1, 2, 0 });
    defer destroy_test_engine(routed_eng);

    const measured = bench_routing_overhead(base_eng, routed_eng);
    const base_ns = measured.base_ns;
    const routed_ns = measured.routed_ns;
    const overhead_ns = measured.overhead_ns;
    const threshold = routing_threshold_ns(300);

    std.debug.print("\n  [WP-134] routing overhead: 1 main + 2 aux\n", .{});
    std.debug.print("    base: {d}ns/block\n", .{base_ns});
    std.debug.print("    routed: {d}ns/block\n", .{routed_ns});
    std.debug.print("    overhead: {d}ns/block\n", .{overhead_ns});
    std.debug.print("    threshold: < {d}ns/block\n", .{threshold});

    if (routing_budget_enforced) try std.testing.expect(overhead_ns < threshold);
}

test "benchmark: multi-out layer mix 4 layers on 4 buses" {
    // The same four layers, all on the main output (see above).
    const base_eng = try setup_multi_out_bench_engine(&[_]u8{ 1, 1, 1, 1 }, &[_]u8{ 0, 0, 0, 0 });
    defer destroy_test_engine(base_eng);
    const routed_eng = try setup_multi_out_bench_engine(&[_]u8{ 1, 1, 1, 1 }, &[_]u8{ 0, 1, 2, 3 });
    defer destroy_test_engine(routed_eng);

    const measured = bench_routing_overhead(base_eng, routed_eng);
    const base_ns = measured.base_ns;
    const routed_ns = measured.routed_ns;
    const overhead_ns = measured.overhead_ns;
    const threshold = routing_threshold_ns(400);

    std.debug.print("\n  [WP-134] layer mix: 4 layers on 4 buses\n", .{});
    std.debug.print("    base: {d}ns/block\n", .{base_ns});
    std.debug.print("    routed: {d}ns/block\n", .{routed_ns});
    std.debug.print("    overhead: {d}ns/block\n", .{overhead_ns});
    std.debug.print("    threshold: < {d}ns/block\n", .{threshold});

    if (routing_budget_enforced) try std.testing.expect(overhead_ns < threshold);
}

test "benchmark: multi-out add_to_bus aux copy" {
    const median_ns = bench_output_buses_add_to_aux();
    const threshold = routing_threshold_ns(100);

    std.debug.print("\n  [WP-134] add_to_bus aux copy\n", .{});
    std.debug.print("    median: {d}ns/copy\n", .{median_ns});
    std.debug.print("    threshold: < {d}ns/copy\n", .{threshold});

    if (routing_budget_enforced) try std.testing.expect(median_ns < threshold);
}

test "benchmark: the NaN guard of the plugin, per block and bus (#526)" {
    // What process_multi adds for each bus it hands the host: both channels
    // of a block looked at, eight samples at a time, nothing to replace.
    // #526 AC-B1.
    var block: [2 * BLOCK_SIZE]f32 = undefined;
    for (&block, 0..) |*x, i| x.* = @sin(@as(f32, @floatFromInt(i)) * 0.013);
    const strict = @import("builtin").mode == .ReleaseFast;
    const iterations: u64 = if (strict) 1_000_000 else 2_000;
    var replaced: u64 = 0;
    for (0..iterations / 10) |_| replaced += Engine.sanitize_samples(&block);
    var timer = try std.time.Timer.start();
    for (0..iterations) |_| {
        replaced += Engine.sanitize_samples(&block);
        std.mem.doNotOptimizeAway(&block);
    }
    const ns_per_bus = timer.read() / iterations;
    // A bus of 128 stereo samples within 200 ns: eight buses, 1.6 us of a
    // block of 2.67 ms.
    const budget: u64 = if (strict) 200 else 200_000;
    std.debug.print("\n  [#526] NaN guard: {d}ns per block and bus (budget {d}ns)\n", .{ ns_per_bus, budget });
    try std.testing.expectEqual(@as(u64, 0), replaced);
    // And it still finds them in the build that measures (ReleaseFast).
    block[3] = std.math.nan(f32);
    block[200] = -std.math.inf(f32);
    try std.testing.expectEqual(@as(u32, 2), Engine.sanitize_samples(&block));
    try std.testing.expect(block[3] == 0.0 and block[200] == 0.0);
    try std.testing.expect(ns_per_bus < budget);
}

test "benchmark: multi-out clear_all zero-fill" {
    const median_ns = bench_output_buses_clear_all();
    const threshold = routing_threshold_ns(200);

    std.debug.print("\n  [WP-134] clear_all zero-fill\n", .{});
    std.debug.print("    median: {d}ns/clear\n", .{median_ns});
    std.debug.print("    threshold: < {d}ns/clear\n", .{threshold});

    if (routing_budget_enforced) try std.testing.expect(median_ns < threshold);
}

// ── WP-090: Lifecycle Benchmarks ─────────────────────────────────────

test "benchmark: Engine.create latency" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;

    const warmup: usize = if (strict) 100 else 10;
    for (0..warmup) |_| {
        const eng = try Engine.create(std.testing.allocator, 44100.0);
        eng.destroy(std.testing.allocator);
    }

    const runs: usize = if (strict) 50 else 5;
    var times: [50]u64 = undefined;
    for (0..runs) |r| {
        var timer = std.time.Timer.start() catch unreachable;
        const eng = try Engine.create(std.testing.allocator, 44100.0);
        times[r] = timer.read();
        eng.destroy(std.testing.allocator);
    }

    std.mem.sortUnstable(u64, times[0..runs], {}, std.sort.asc(u64));
    const median_ns = times[runs / 2];
    const median_us = median_ns / 1000;

    const budget_us: u64 = if (builtin.mode == .Debug) 10_000 else 1000;
    const pass = median_us < budget_us;
    std.debug.print("\n[WP-090] Engine.create: {}us (budget: {}us, mode={s}) {s}\n", .{
        median_us, budget_us, @tagName(builtin.mode), if (pass) "PASS" else "<<< FAIL >>>",
    });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: Engine.prepare_realtime" {
    // No budget in WP-090: making 42 MB resident alone takes 6 ms on the
    // appliance (measured with a bare mapping). Printed so that the time
    // from nothing to an engine that is ready for the audio thread is on
    // record next to the time of create.
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const runs: usize = if (strict) 20 else 2;
    var times: [20]u64 = undefined;
    for (0..runs) |r| {
        const eng = try Engine.create(std.testing.allocator, 44100.0);
        defer eng.destroy(std.testing.allocator);
        var timer = std.time.Timer.start() catch unreachable;
        eng.prepare_realtime();
        times[r] = timer.read();
    }
    std.mem.sortUnstable(u64, times[0..runs], {}, std.sort.asc(u64));
    std.debug.print("\n[WP-090] Engine.prepare_realtime: {}us (no budget, mode={s})\n", .{ times[runs / 2] / 1000, @tagName(builtin.mode) });
}

fn note_start_block_ns(eager: bool, rounds: usize) !u64 {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.eager_gear = eager;
    eng.prepare_realtime();
    eng.param_state.set_param(.env_release, 0.005);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var times: [400]u64 = undefined;
    for (0..rounds) |round| {
        for (0..32) |n| eng.handle_midi_event(&[_]u8{ 0x90, @intCast(36 + n), 100 });
        var timer = std.time.Timer.start() catch unreachable;
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        times[round] = timer.read();
        for (0..32) |n| eng.handle_midi_event(&[_]u8{ 0x80, @intCast(36 + n), 0 });
        var guard: usize = 0;
        while (eng.voice_manager.any_active() and guard < 2000) : (guard += 1) eng.process(&out_l, &out_r, BLOCK_SIZE);
    }
    std.mem.sortUnstable(u64, times[0..rounds], {}, std.sort.asc(u64));
    return times[rounds / 2];
}

test "benchmark: the block in which 32 notes start" {
    // Default patch (one saw per voice): none of the gear is in use. Before,
    // every note start reset all of it anyway.
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const rounds: usize = if (strict) 400 else 4;
    const all_gear_ns = try note_start_block_ns(true, rounds);
    const on_demand_ns = try note_start_block_ns(false, rounds);
    std.debug.print("\n[WP-191] block in which 32 notes start: {}us with all gear reset per note, {}us with gear on demand\n", .{ all_gear_ns / 1000, on_demand_ns / 1000 });
    if (strict) try std.testing.expect(on_demand_ns < all_gear_ns);
}

fn voices_block_ns(bypass: bool, rounds: usize) !u64 {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.prepare_realtime();
    eng.param_state.set_param(.filter_bypass, if (bypass) 1.0 else 0.0);
    for (0..32) |n| eng.handle_midi_event(&[_]u8{ 0x90, @intCast(36 + n), 100 });
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for (0..200) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    var best: u64 = std.math.maxInt(u64);
    var timer = std.time.Timer.start() catch unreachable;
    for (0..rounds) |_| {
        timer.reset();
        for (0..20) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
        best = @min(best, timer.read() / 20);
    }
    return best;
}

test "benchmark: 32 voices with the filters bypassed" {
    // No budget: #427 asks for the number. A bypassed filter is not computed.
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    const rounds: usize = if (strict) 200 else 3;
    const with_filter = try voices_block_ns(false, rounds);
    const bypassed = try voices_block_ns(true, rounds);
    std.debug.print("\n[WP-191] 32 voices, one block: {}ns with the filter, {}ns with the filters bypassed\n", .{ with_filter, bypassed });
    if (strict) try std.testing.expect(bypassed < with_filter);
}

test "benchmark: Engine.destroy latency" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;

    const warmup: usize = if (strict) 100 else 10;
    for (0..warmup) |_| {
        const eng = try Engine.create(std.testing.allocator, 44100.0);
        eng.destroy(std.testing.allocator);
    }

    const runs: usize = if (strict) 50 else 5;
    var times: [50]u64 = undefined;
    for (0..runs) |r| {
        const eng = try Engine.create(std.testing.allocator, 44100.0);
        var timer = std.time.Timer.start() catch unreachable;
        eng.destroy(std.testing.allocator);
        times[r] = timer.read();
    }

    std.mem.sortUnstable(u64, times[0..runs], {}, std.sort.asc(u64));
    const median_ns = times[runs / 2];
    const median_us = median_ns / 1000;

    const budget_us: u64 = if (builtin.mode == .Debug) 5_000 else 500;
    const pass = median_us < budget_us;
    std.debug.print("\n[WP-090] Engine.destroy: {}us (budget: {}us, mode={s}) {s}\n", .{
        median_us, budget_us, @tagName(builtin.mode), if (pass) "PASS" else "<<< FAIL >>>",
    });
    if (strict) try std.testing.expect(pass);
}

test "benchmark: BC6, 32 voices x unison 8 with a fold, Eco, under 5 ms a block (#359 AC-ROB-7)" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    bc6_setup(eng);
    eng.param_state.set_param(.quality_tier, 0.0); // Eco
    for (BC6_NOTES) |n| eng.handle_midi_event(&[_]u8{ 0x90, n, 100 });
    const block = bench_engine_process(eng);
    const median_ns = block.median_ns;
    const budget_ns: f64 = @as(f64, BLOCK_SIZE) / 44100.0 * 1e9;
    std.debug.print("\n  [#359] BC6 32 voices x unison 8 + fold, Eco, 128 samples\n    {f} ({d:.0} % of the {d:.0} us a block lasts)\n", .{ block, 100.0 * @as(f64, @floatFromInt(median_ns)) / budget_ns, budget_ns / 1000.0 });
    if (builtin.mode == .ReleaseFast) try std.testing.expect(median_ns < 5_000_000);
}

test "benchmark: engine.process, the arpeggiator in thirty-seconds over four keys, mean of a second of blocks (#537)" {
    // A note-on and a note-off every 21.5 blocks at 120 bpm: the blocks
    // they fall in are made in two stretches (#537). Measured against the
    // same patch where every block was one.
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.arp_on, 1.0);
    eng.param_state.set_param(.arp_rate, 1.0); // thirty-seconds
    eng.param_state.set_param(.arp_gate, 0.5);
    eng.param_state.set_param(.arp_probability, 1.0);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    eng.process(&l, &r, BLOCK_SIZE);
    for ([_]u8{ 48, 52, 55, 60 }) |n| eng.handle_midi_event(&[_]u8{ 0x90, n, 100 });
    for (0..100) |_| eng.process(&l, &r, BLOCK_SIZE);
    const blocks = 345;
    var timer = try std.time.Timer.start();
    for (0..blocks) |_| {
        eng.process(&l, &r, BLOCK_SIZE);
        std.mem.doNotOptimizeAway(&l);
    }
    const mean_ns = timer.read() / blocks;
    std.debug.print("\n  [#537] engine.process, arpeggiator in thirty-seconds, 4 keys\n    mean: {d}ns\n", .{mean_ns});
}

test "benchmark: engine.process, 16 voices with oscillator 2 synced to oscillator 1, saw and triangle (#530)" {
    for ([_]f64{ 1.0, 3.0 }) |wave| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, 1.0); // saw, the master
        eng.param_state.set_param(.osc1_level, 0.3);
        eng.param_state.set_param(.osc2_engine, wave); // 1 saw, 3 triangle
        eng.param_state.set_param(.osc2_level, 0.6);
        eng.param_state.set_param(.osc2_sync, 1.0);
        // Eleven semitones over the master.
        eng.param_state.set_param(.osc2_octave, 1.0);
        eng.param_state.set_param(.osc2_detune, -100.0);
        for (0..16) |i| eng.handle_midi_event(&[_]u8{ 0x90, @intCast(48 + i), 100 });
        const block = bench_engine_process(eng);
        std.debug.print("\n  [#530] engine.process, 16 voices, oscillator 2 synced, {s}\n    {f}\n", .{ if (wave == 1.0) "saw" else "triangle", block });
        // 64 voices have a P99 of 2.0 ms a block: 2000 us / 64 * 16 = 500 us
        // for 16 of them, whatever they play. (79 to 88 us when it was written.)
        const bound_ns: u64 = if (builtin.mode == .Debug) 500_000 * 100 else 500_000;
        try std.testing.expect(block.median_ns <= bound_ns and block.p99_ns <= bound_ns);
    }
}

test "benchmark: engine.process, 16 voices of which oscillators 2 and 3 are hard synced unisons of 16" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    for ([_]param.ParamID{ .osc1_engine, .osc2_engine, .osc3_engine }) |id| eng.param_state.set_param(id, 1.0);
    eng.param_state.set_param(.osc1_level, 0.0);
    for ([_]param.ParamID{ .osc2_level, .osc3_level }) |id| eng.param_state.set_param(id, 0.5);
    for ([_]param.ParamID{ .osc2_uni_count, .osc3_uni_count }) |id| eng.param_state.set_param(id, 16.0);
    for ([_]param.ParamID{ .osc2_uni_detune, .osc3_uni_detune }) |id| eng.param_state.set_param(id, 0.3);
    for ([_]param.ParamID{ .osc2_uni_spread, .osc3_uni_spread, .osc2_sync, .osc3_sync }) |id| eng.param_state.set_param(id, 1.0);
    for (0..16) |i| eng.handle_midi_event(&[_]u8{ 0x90, @intCast(48 + i), 100 });
    const block = bench_engine_process(eng);
    std.debug.print("\n  engine.process, 16 voices, two hard synced unisons of 16\n    {f}\n", .{block});
    try std.testing.expectEqual(@as(usize, 16), eng.voice_manager.active_count());
    // The P99 of a block is at most 2.0 ms, whatever is played.
    const bound_ns: u64 = if (builtin.mode == .Debug) 2_000_000 * 100 else 2_000_000;
    try std.testing.expect(block.p99_ns <= bound_ns);
}

/// `engine.process` of 8 voices while the scopes capture in every block (a
/// UI reading at its fastest).
fn bench_engine_process_capturing(eng: *Engine) BlockTimes {
    var out_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var out_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    for (0..100) |_| {
        eng.osc_scope.want.store(true, .release);
        eng.process(&out_l, &out_r, BLOCK_SIZE);
    }
    var times: [BENCH_DROPPED + BENCH_BLOCKS]u64 = undefined;
    for (&times) |*t| {
        eng.osc_scope.want.store(true, .release);
        var timer = std.time.Timer.start() catch {
            t.* = 0;
            continue;
        };
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        t.* = timer.read();
        std.mem.doNotOptimizeAway(&out_l);
        std.mem.doNotOptimizeAway(&out_r);
    }
    return block_times(&times, BENCH_DROPPED);
}

test "benchmark: engine.process 8 voices while the oscillator scopes capture (#540)" {
    const eng = try setup_bench_engine(8);
    defer destroy_test_engine(eng);
    const block = bench_engine_process_capturing(eng);
    const median_ns = block.median_ns;
    // The budget of "engine.process 8 voices": what a capture costs has to fit in it.
    const threshold: f64 = if (@import("builtin").mode == .Debug) 3000000.0 else 30000.0;
    std.debug.print("\n  [#540] engine.process 8 voices, the scopes capturing\n", .{});
    std.debug.print("    {f}\n", .{block});
    try std.testing.expect(@as(f64, @floatFromInt(median_ns)) < threshold);
}

test "benchmark: engine.process, 16 voices on a wavetable and on a genome" {
    // The genetic oscillator reads its genome's table the wavetable's way:
    // it is to cost what a wavetable voice costs.
    const shared_wavetables = engine_zig.shared_wavetables;
    for ([_]u8{ param.OSC_ENGINE_WAVETABLE, param.OSC_ENGINE_GENETIC }) |osc_engine| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.wt_factory = try shared_wavetables.factory();
        for (&eng.parts) |*part| part.wt_engine = eng.wt_factory.?;
        eng.param_state.set_param(.osc1_engine, @floatFromInt(osc_engine));
        eng.param_state.set_param(.osc1_level, 0.6);
        eng.param_state.set_param(.osc2_level, 0.0);
        eng.param_state.set_param(.osc3_level, 0.0);
        eng.param_state.set_param(.wt_frame_pos, 0.3);
        for (0..16) |i| eng.handle_midi_event(&[_]u8{ 0x90, @intCast(48 + i), 100 });
        const block = bench_engine_process(eng);
        std.debug.print("\n  engine.process, 16 voices, oscillator 1 {s}\n    {f}\n", .{ if (osc_engine == param.OSC_ENGINE_WAVETABLE) "wavetable" else "genetic", block });
    }
}

test "benchmark: the vocoder's cost per block, Classic 20 and 40 bands and Clear, and at rest in the chain (WP-451, AC-B1)" {
    const strict = builtin.mode == .ReleaseFast;
    const fx_vocoder = @import("../fx_vocoder.zig");
    const dispersion = @import("../../dsp/utilities/dispersion.zig");
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    var m: [BLOCK_SIZE]f32 = undefined;
    // The vocoder's settings at their defaults; the rest of the parameters
    // are not read by it.
    var values: [param.PARAM_COUNT]f64 = .{0.0} ** param.PARAM_COUNT;
    const ids = [_]param.ParamID{ .fx_vocoder_mode, .fx_vocoder_bands, .fx_vocoder_response, .fx_vocoder_formant, .fx_vocoder_sibilance, .fx_vocoder_flatten, .fx_vocoder_mix };
    for (ids) |id| values[@intFromEnum(id)] = param.spec(id).default;
    const blocks: usize = if (strict) 20_000 else 200;
    const Case = struct { name: []const u8, mix: f64, clear: bool, bands: f64 };
    const cases = [_]Case{
        .{ .name = "at rest (mix 0)", .mix = 0.0, .clear = false, .bands = 20 },
        .{ .name = "Classic, 20 bands", .mix = 1.0, .clear = false, .bands = 20 },
        .{ .name = "Classic, 40 bands", .mix = 1.0, .clear = false, .bands = 40 },
        .{ .name = "Clear", .mix = 1.0, .clear = true, .bands = 20 },
    };
    var mean_ns: [cases.len]u64 = undefined;
    var worst_ns: [cases.len]u64 = undefined;
    var p99_ns: [cases.len]u64 = undefined;
    const fx = try std.testing.allocator.create(fx_vocoder.VocoderFx);
    defer std.testing.allocator.destroy(fx);
    for (cases, 0..) |c, k| {
        fx.* = .{};
        fx.init(48000.0, try dispersion.for_rate(48000.0));
        values[@intFromEnum(param.ParamID.fx_vocoder_mix)] = c.mix;
        values[@intFromEnum(param.ParamID.fx_vocoder_mode)] = if (c.clear) 1.0 else 0.0;
        values[@intFromEnum(param.ParamID.fx_vocoder_bands)] = c.bands;
        var phase: f32 = 0.0;
        var seed: u32 = 451;
        // Warm up past the fade and the gain's settling, then measure.
        var total: u64 = 0;
        var worst: u64 = 0;
        // Every block's time, for the 99th percentile (AC-B1 judges P99; the
        // worst alone is also the host's: the test runs without real-time
        // priority).
        const times = try std.testing.allocator.alloc(u64, blocks);
        defer std.testing.allocator.free(times);
        for (0..blocks + 400) |b| {
            for (&l, &r, &m) |*a, *bb, *cc| {
                phase = @mod(phase + 65.406 / 48000.0, 1.0);
                a.* = 0.3 * (2.0 * phase - 1.0);
                bb.* = a.*;
                seed ^= seed << 13;
                seed ^= seed >> 17;
                seed ^= seed << 5;
                cc.* = 0.2 * (@as(f32, @floatFromInt(seed)) / 4294967296.0 - 0.5);
            }
            var timer = std.time.Timer.start() catch unreachable;
            _ = fx.run(&values, &l, &r, &m);
            const t = timer.read();
            std.mem.doNotOptimizeAway(&l);
            if (b >= 400) {
                total += t;
                worst = @max(worst, t);
                times[b - 400] = t;
            }
        }
        std.mem.sort(u64, times, {}, std.sort.asc(u64));
        mean_ns[k] = total / blocks;
        worst_ns[k] = worst;
        p99_ns[k] = times[blocks * 99 / 100];
        std.debug.print("\n[WP-451] vocoder in the chain, block of 128 stereo at 48 kHz, {s}: mean {d} ns, P99 {d} ns, worst {d} ns", .{ c.name, mean_ns[k], p99_ns[k], worst_ns[k] });
    }
    std.debug.print("\n", .{});
    // In ReleaseFast on the machine it plays on: at rest next to nothing (a hundredth
    // of a percent of the block of 2.9 ms), the costliest kind within a
    // tenth of the block on the mean.
    if (strict) {
        try std.testing.expect(mean_ns[0] < 300);
        for (mean_ns[1..]) |t| try std.testing.expect(t < 290_000);
        // And the 99th percentile of every kind within a tenth of the block
        // as well: no burst of the analysis in one block in a hundred.
        for (p99_ns[1..]) |t| try std.testing.expect(t < 290_000);
    }
}

test "benchmark: engine.process 8 voices with the vocoder at rest and sounding, Classic 40 bands and Clear (WP-451, AC-B1)" {
    const strict = builtin.mode == .ReleaseFast;
    const blocks: usize = if (strict) 4000 else 100;
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var mean_ns: [3]u64 = undefined;
    var p99_ns: [3]u64 = undefined;
    const names = [_][]const u8{ "at rest (mix 0)", "Classic, 40 bands, mix 1", "Clear, mix 1" };
    const times = try std.testing.allocator.alloc(u64, blocks);
    defer std.testing.allocator.free(times);
    for (0..3) |k| {
        const eng = try setup_bench_engine(8);
        defer destroy_test_engine(eng);
        if (k > 0) {
            eng.param_state.set_param(.fx_vocoder_mix, 1.0);
            eng.param_state.set_param(.fx_vocoder_bands, 40.0);
            eng.param_state.set_param(.fx_vocoder_mode, if (k == 2) 1.0 else 0.0);
        }
        for (0..400) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
        var total: u64 = 0;
        for (times) |*t| {
            var timer = std.time.Timer.start() catch unreachable;
            eng.process(&out_l, &out_r, BLOCK_SIZE);
            t.* = timer.read();
            std.mem.doNotOptimizeAway(&out_l);
            total += t.*;
        }
        std.mem.sortUnstable(u64, times, {}, std.sort.asc(u64));
        mean_ns[k] = total / blocks;
        p99_ns[k] = times[blocks * 99 / 100];
        std.debug.print("\n[WP-451] engine.process 8 voices, vocoder {s}: mean {d} ns, P99 {d} ns", .{ names[k], mean_ns[k], p99_ns[k] });
    }
    std.debug.print("\n", .{});
    // AC-B1: P99 under 2.0 ms a block, whatever the vocoder does.
    if (strict) for (p99_ns) |t| try std.testing.expect(t < 2_000_000);
}

test "benchmark: engine.process, 16 voices through the phaser filter, its cutoff moved by the LFO and at rest (#513)" {
    // phaser_motion_pad's filter: the phaser at 3 kHz, resonance 0.575 and
    // drive 0.24, its cutoff moved by the first LFO (slow_mod) or at rest.
    for ([_]f64{ 0.35, 0.0 }) |depth| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, 1.0);
        eng.param_state.set_param(.filter_type, 4.0);
        eng.param_state.set_param(.filter_cutoff, 3000.0);
        eng.param_state.set_param(.filter_resonance, 0.575);
        eng.param_state.set_param(.filter_drive, 0.24);
        eng.param_state.set_param(.lfo_rate, 0.35);
        eng.param_state.set_param(.lfo_depth, depth);
        for (0..16) |i| eng.handle_midi_event(&[_]u8{ 0x90, @intCast(48 + i), 100 });
        const block = bench_engine_process(eng);
        std.debug.print("\n  [#513] engine.process, 16 voices, phaser filter, cutoff {s}\n    {f}\n", .{ if (depth > 0.0) "moved by the LFO" else "at rest", block });
    }
}

test "benchmark: engine.process 64 voices through the ladder, their ladders four at a time against one by one" {
    // One binary, both ways alternating over 21 rounds. What the ladders
    // cost is the block with them less the block with the filter out of the
    // signal. The limit is the budget: a P99 under 2.0 ms with 64 voices.
    const eng = try setup_bench_engine(64);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.filter_type, 1.0);
    eng.param_state.set_param(.filter_cutoff, 1500.0);
    eng.param_state.set_param(.filter_resonance, 0.5);
    const rounds = 21;
    var four: [rounds]u64 = undefined;
    var one: [rounds]u64 = undefined;
    var none: [rounds]u64 = undefined;
    for (0..rounds) |r| {
        for (0..3) |step| {
            const way = (r + step) % 3;
            eng.param_state.set_param(.filter_bypass, if (way == 2) 1.0 else 0.0);
            eng.test_ladders_alone = way == 1;
            const ns = bench_engine_process(eng).median_ns;
            switch (way) {
                0 => four[r] = ns,
                1 => one[r] = ns,
                else => none[r] = ns,
            }
        }
    }
    eng.test_ladders_alone = false;
    for ([_]*[rounds]u64{ &four, &one, &none }) |t| std.mem.sortUnstable(u64, t, {}, std.sort.asc(u64));
    const f: f64 = @floatFromInt(four[rounds / 2]);
    const o: f64 = @floatFromInt(one[rounds / 2]);
    const n: f64 = @floatFromInt(none[rounds / 2]);

    // What decides: the P99 of 1000 blocks four at a time.
    const optimized = builtin.mode != .Debug;
    eng.param_state.set_param(.filter_bypass, 0.0);
    const block = bench_engine_process(eng);
    std.debug.print("\n  [engine.process] 64 voices through the ladder\n    {f}\n    one by one {d:.0} ns, filter out of the signal {d:.0} ns: a ladder {d:.0} ns four at a time, {d:.0} ns alone\n", .{ block, o, n, (f - n) / 64.0, (o - n) / 64.0 });
    const threshold: u64 = if (optimized) 2_000_000 else 200_000_000;
    try std.testing.expect(block.p99_ns < threshold);
}

/// 64 voices at the lowest notes there are, all three oscillators on the
/// engine `kind`: the time of the block the notes begin in, of a block while
/// a vibrato of 50 cents moves every pitch, and of one while the wheel is
/// thrown from end to end over the widest range it has.
const LowestNotes = struct {
    begin_median_ns: u64,
    begin_p99_ns: u64,
    begin_largest_ns: u64,
    /// Which of the strikes that was.
    begin_largest_at: usize,
    vibrato_median_ns: u64,
    vibrato_p99_ns: u64,
    vibrato_largest_ns: u64,
    thrown: BlockTimes,
    loudest: f32,

    const strict = builtin.mode == .ReleaseFast;
    const begins: usize = if (strict) 200 else 2;
    const blocks: usize = if (strict) 8000 else 8;

    fn measure(kind: f32) !LowestNotes {
        const alloc = std.testing.allocator;
        const times = try alloc.alloc(u64, blocks);
        defer alloc.free(times);
        const eng = try setup_bench_engine(0);
        defer destroy_test_engine(eng);
        // As every host does before the first block: without it the first
        // strike takes the page faults of every string.
        eng.prepare_realtime();
        for ([_]param.ParamID{ .osc1_engine, .osc2_engine, .osc3_engine }) |id| eng.param_state.set_param(id, kind);
        for ([_]param.ParamID{ .osc1_level, .osc2_level, .osc3_level }) |id| eng.param_state.set_param(id, 0.7);
        for ([_]param.ParamID{ .osc1_octave, .osc2_octave, .osc3_octave }) |id| eng.param_state.set_param(id, -3.0);
        eng.param_state.set_param(.env_release, 0.001);
        eng.param_state.set_param(.lfo_rate, 6.0);
        eng.param_state.set_param(.lfo_depth, 1.0);
        const route = param.MOD_MATRIX_BASE;
        for ([_]f64{ 0.0, 2.0, 0.0 }, 0..) |v, k| eng.param_state.set_param(@enumFromInt(route + k), v);
        var left: [BLOCK_SIZE]f32 = undefined;
        var right: [BLOCK_SIZE]f32 = undefined;
        var got: LowestNotes = undefined;
        got.loudest = 0.0;
        for (times[0..begins]) |*t| {
            for (0..64) |key| eng.handle_midi_event(&[_]u8{ 0x90, @intCast(key), 100 });
            var timer = try std.time.Timer.start();
            eng.process(&left, &right, BLOCK_SIZE);
            t.* = timer.read();
            try std.testing.expectEqual(@as(usize, 64), eng.voice_manager.active_count());
            for (0..64) |key| eng.handle_midi_event(&[_]u8{ 0x80, @intCast(key), 0 });
            for (0..400) |_| if (eng.voice_manager.active_count() > 0) eng.process(&left, &right, BLOCK_SIZE);
            try std.testing.expectEqual(@as(usize, 0), eng.voice_manager.active_count());
        }
        got.begin_largest_at = std.mem.indexOfMax(u64, times[0..begins]);
        std.mem.sortUnstable(u64, times[0..begins], {}, std.sort.asc(u64));
        got.begin_median_ns = times[begins / 2];
        got.begin_p99_ns = times[begins * 99 / 100];
        got.begin_largest_ns = times[begins - 1];
        eng.param_state.set_param(@enumFromInt(route + 2), 0.25);
        for (0..64) |key| eng.handle_midi_event(&[_]u8{ 0x90, @intCast(key), 100 });
        for (times) |*t| {
            var timer = try std.time.Timer.start();
            eng.process(&left, &right, BLOCK_SIZE);
            t.* = timer.read();
            for (left) |v| got.loudest = @max(got.loudest, @abs(v));
        }
        try std.testing.expectEqual(@as(usize, 64), eng.voice_manager.active_count());
        std.mem.sortUnstable(u64, times, {}, std.sort.asc(u64));
        got.vibrato_median_ns = times[blocks / 2];
        got.vibrato_p99_ns = times[blocks * 99 / 100];
        got.vibrato_largest_ns = times[blocks - 1];
        // Three octaves up, where no string is longer than its delay line and
        // every one of them moves: 24 semitones either way, to the other end
        // every eight blocks.
        eng.param_state.set_param(@enumFromInt(route + 2), 0.0);
        for ([_]param.ParamID{ .osc1_octave, .osc2_octave, .osc3_octave }) |id| eng.param_state.set_param(id, 0.0);
        eng.param_state.set_param(.pitch_bend_range, 24.0);
        for (0..50) |_| eng.process(&left, &right, BLOCK_SIZE);
        for (times, 0..) |*t, b| {
            const end: u8 = if (b / 8 % 2 == 0) 0x7F else 0x00;
            if (b % 8 == 0) eng.handle_midi_event(&[_]u8{ 0xE0, end, end });
            var timer = try std.time.Timer.start();
            eng.process(&left, &right, BLOCK_SIZE);
            t.* = timer.read();
        }
        try std.testing.expectEqual(@as(usize, 64), eng.voice_manager.active_count());
        got.thrown = block_times(times, 0);
        return got;
    }

    /// Heard, 2.0 ms a block at the 99th percentile, and none longer than
    /// the 2.9 ms it lasts.
    fn in_time(got: LowestNotes) !void {
        if (!strict) return;
        try std.testing.expect(got.loudest > 0.01);
        try std.testing.expect(got.begin_p99_ns < 2_000_000);
        try std.testing.expect(got.vibrato_p99_ns < 2_000_000);
        try std.testing.expect(got.begin_largest_ns < 2_900_000);
        try std.testing.expect(got.vibrato_largest_ns < 2_900_000);
        try std.testing.expect(got.thrown.p99_ns < 2_000_000);
        try std.testing.expect(got.thrown.max_ns < 2_900_000);
    }

    fn print(got: LowestNotes, name: []const u8) void {
        std.debug.print("\n[lowest notes] {s}: the block 64 notes begin in, {d} times: {d} us median, {d} us p99, {d} us the largest (strike {d}); with a vibrato, {d} blocks: {d} us median, {d} us p99, {d} us the largest; the wheel thrown from end to end, {d} us median, {d} us p99, {d} us the largest; peak {d:.4}\n", .{
            name,                     begins,                       got.begin_median_ns / 1000, got.begin_p99_ns / 1000,       got.begin_largest_ns / 1000, got.begin_largest_at,
            blocks,                   got.vibrato_median_ns / 1000, got.vibrato_p99_ns / 1000,  got.vibrato_largest_ns / 1000, got.thrown.median_ns / 1000, got.thrown.p99_ns / 1000,
            got.thrown.max_ns / 1000, got.loudest,
        });
    }
};

test "benchmark: 64 of the lowest notes on three formant oscillators, as they begin, under a vibrato and with the wheel thrown" {
    // The level of the formant oscillator is a sum over every overtone below
    // half the rate: hundreds of them at these notes. 2.0 ms a block, and
    // none longer than the 2.9 ms it lasts.
    const got = try LowestNotes.measure(engine_zig.FORMANT_ENGINE_PARAM_VALUE);
    got.print("formant");
    try got.in_time();
}

test "benchmark: 64 of the lowest notes on three plucked strings, as they begin, under a vibrato and with the wheel thrown" {
    // A string is filled with a burst as long as a period in the block its
    // note begins in: 4096 samples at these notes.
    const got = try LowestNotes.measure(engine_zig.PHYSICAL_ENGINE_PARAM_VALUE);
    got.print("plucked string");
    try got.in_time();
}

// ── A voice limit under many notes (voice_limit) ─────────────────────

test "benchmark: the block a voice limit makes room in, with 64 of the lowest notes sounding" {
    // Two ways to the most work: the limit went from 64 to 1 and one note
    // comes, which looks 64 times for the one that goes; and 64 notes come at
    // a limit of 64, each of which looks once. The second without a limit too,
    // for what the notes cost by themselves. The notes are handed over inside
    // the time, unlike above: that is where the voices are chosen.
    const strict = builtin.mode == .ReleaseFast;
    const strikes: usize = if (strict) 200 else 2;
    const Case = struct { name: []const u8, limit: f64, notes: usize };
    const eng = try setup_bench_engine(0);
    defer destroy_test_engine(eng);
    eng.prepare_realtime();
    for ([_]param.ParamID{ .osc1_engine, .osc2_engine, .osc3_engine }) |id| eng.param_state.set_param(id, 1.0);
    for ([_]param.ParamID{ .osc1_level, .osc2_level, .osc3_level }) |id| eng.param_state.set_param(id, 0.7);
    eng.param_state.set_param(.env_attack, 0.001);
    eng.param_state.set_param(.env_sustain, 1.0);
    eng.param_state.set_param(.env_release, 0.001);
    var left: [BLOCK_SIZE]f32 = undefined;
    var right: [BLOCK_SIZE]f32 = undefined;
    for ([_]Case{
        .{ .name = "one note, the limit from 64 to 1", .limit = 1.0, .notes = 1 },
        .{ .name = "64 notes at a limit of 64", .limit = 64.0, .notes = 64 },
        .{ .name = "64 notes without a limit", .limit = 0.0, .notes = 64 },
    }) |case| {
        var times: [200]u64 = undefined;
        var loudest: f32 = 0.0;
        for (times[0..strikes]) |*t| {
            eng.param_state.set_param(.voice_limit, 0.0);
            eng.process(&left, &right, BLOCK_SIZE);
            for (0..64) |key| eng.handle_midi_event(&[_]u8{ 0x90, @intCast(key), 100 });
            for (0..8) |_| eng.process(&left, &right, BLOCK_SIZE);
            try std.testing.expectEqual(@as(usize, 64), eng.voice_manager.active_count());
            eng.param_state.set_param(.voice_limit, case.limit);
            var timer = try std.time.Timer.start();
            for (0..case.notes) |n| eng.handle_midi_event(&[_]u8{ 0x90, @intCast(64 + n), 100 });
            eng.process(&left, &right, BLOCK_SIZE);
            t.* = timer.read();
            for (left) |v| loudest = @max(loudest, @abs(v));
            // The fade of a note that gives way is over: the limit holds.
            for (0..8) |_| eng.process(&left, &right, BLOCK_SIZE);
            try std.testing.expectEqual(if (case.limit > 0.0) @as(usize, @intFromFloat(case.limit)) else 128, eng.voice_manager.active_count());
            for (0..128) |key| eng.handle_midi_event(&[_]u8{ 0x80, @intCast(key), 0 });
            for (0..400) |_| if (eng.voice_manager.active_count() > 0) eng.process(&left, &right, BLOCK_SIZE);
            try std.testing.expectEqual(@as(usize, 0), eng.voice_manager.active_count());
        }
        std.mem.sortUnstable(u64, times[0..strikes], {}, std.sort.asc(u64));
        std.debug.print("\n[voice limit] {s}, {d} times: {d} us median, {d} us p99, {d} us the largest; peak {d:.4}\n", .{
            case.name, strikes, times[strikes / 2] / 1000, times[strikes * 99 / 100] / 1000, times[strikes - 1] / 1000, loudest,
        });
        try std.testing.expect(loudest > 0.01);
        if (strict) {
            try std.testing.expect(times[strikes * 99 / 100] < 2_000_000);
            try std.testing.expect(times[strikes - 1] < 2_900_000);
        }
    }
}
