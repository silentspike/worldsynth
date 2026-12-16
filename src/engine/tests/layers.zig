//! The engine's tests: layers, their outputs and MIDI learn.
//! Moved out of engine.zig unchanged (2026-11-26): a file for each part of
//! the engine, so that work on different parts does not meet at the end of
//! one file. A new test goes into the file of its part.

const param = @import("../param.zig");
const std = @import("std");
const voice = @import("../../dsp/voice.zig");

const engine_zig = @import("../engine.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;
const OUTPUT_BUS_COUNT = engine_zig.OUTPUT_BUS_COUNT;
const OutputBuses = engine_zig.OutputBuses;

const test_support = @import("support.zig");
const create_test_engine = test_support.create_test_engine;
const destroy_test_engine = test_support.destroy_test_engine;
const set_layer = test_support.set_layer;

fn bus_has_signal(bus: *const [2][BLOCK_SIZE]f32) bool {
    for (0..BLOCK_SIZE) |i| {
        if (bus[0][i] != 0.0 or bus[1][i] != 0.0) return true;
    }
    return false;
}

fn expect_only_bus_has_signal(output_buses: *const OutputBuses, expected_bus: usize) !void {
    for (0..OUTPUT_BUS_COUNT) |bus_idx| {
        if (bus_idx == expected_bus) {
            try std.testing.expect(bus_has_signal(&output_buses.buses[bus_idx]));
        } else {
            try std.testing.expect(!bus_has_signal(&output_buses.buses[bus_idx]));
        }
    }
}

fn sum_all_buses(output_buses: *const OutputBuses, out_l: *[BLOCK_SIZE]f32, out_r: *[BLOCK_SIZE]f32) void {
    @memset(out_l[0..], 0.0);
    @memset(out_r[0..], 0.0);

    for (0..OUTPUT_BUS_COUNT) |bus_idx| {
        for (0..BLOCK_SIZE) |i| {
            out_l[i] += output_buses.buses[bus_idx][0][i];
            out_r[i] += output_buses.buses[bus_idx][1][i];
        }
    }
}

fn expect_bus_sum_matches_reference(output_buses: *const OutputBuses, ref_l: []const f32, ref_r: []const f32, tolerance: f32) !void {
    var sum_l: [BLOCK_SIZE]f32 = undefined;
    var sum_r: [BLOCK_SIZE]f32 = undefined;
    sum_all_buses(output_buses, &sum_l, &sum_r);

    for (0..BLOCK_SIZE) |i| {
        try std.testing.expectApproxEqAbs(ref_l[i], sum_l[i], tolerance);
        try std.testing.expectApproxEqAbs(ref_r[i], sum_r[i], tolerance);
    }
}

test "midi learn: a learned controller sets its parameter without waiting, in its layer, and the UI is told (WP-499)" {
    // It went to the parameters through the lock of the UI thread, on the
    // audio thread; the standalone never handed on what came there.
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    eng.midi_learn.map_cc(74, @intFromEnum(param.ParamID.filter_cutoff), 100.0, 10100.0);
    // A parameter of layer B: B takes it, nothing of layer A moves.
    eng.midi_learn.map_cc(75, param.number_of(1, .filter_resonance), 0.0, 1.0);
    const resonance_before = eng.param_state.read_snapshot().values[@intFromEnum(param.ParamID.filter_resonance)];
    eng.handle_midi_event(&[_]u8{ 0xB0, 74, 127 });
    eng.handle_midi_event(&[_]u8{ 0xB0, 75, 127 });
    // In effect for the block at once.
    try std.testing.expectEqual(@as(f64, 10100.0), eng.part_at(0).params_local.values[@intFromEnum(param.ParamID.filter_cutoff)]);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    const published = eng.param_state.read_snapshot();
    try std.testing.expectEqual(@as(f64, 10100.0), published.values[@intFromEnum(param.ParamID.filter_cutoff)]);
    try std.testing.expectEqual(resonance_before, published.values[@intFromEnum(param.ParamID.filter_resonance)]);
    try std.testing.expectEqual(@as(f64, 1.0), eng.layer_state(1).read_snapshot().values[@intFromEnum(param.ParamID.filter_resonance)]);
    try std.testing.expectEqual(@as(usize, 0), eng.part_at(0).rt_dirty_count);
    try std.testing.expectEqual(@as(usize, 0), eng.part_at(1).rt_dirty_count);
}

/// A patch that is heard in every part of a block: two oscillators, a
/// resonant filter moved by the LFO, a delay, a reverb, a place off centre.
fn layer_patch(eng: *Engine, layer: usize) void {
    const values = .{
        .{ param.ParamID.osc1_engine, 1.0 },      .{ param.ParamID.osc2_engine, 2.0 },     .{ param.ParamID.osc2_level, 0.6 },
        .{ param.ParamID.osc2_detune, 9.0 },      .{ param.ParamID.filter_cutoff, 900.0 }, .{ param.ParamID.filter_resonance, 0.5 },
        .{ param.ParamID.lfo_rate, 3.0 },         .{ param.ParamID.lfo_depth, 0.7 },       .{ param.ParamID.fx_delay_mix, 0.3 },
        .{ param.ParamID.fx_delay_time_l, 80.0 }, .{ param.ParamID.fx_reverb_mix, 0.25 },  .{ param.ParamID.master_pan, -0.3 },
        .{ param.ParamID.env_release, 0.1 },      .{ param.ParamID.drift_amount, 0.4 },
    };
    inline for (values) |pair| set_layer(eng, layer, pair[0], pair[1]);
}

fn render_blocks(eng: *Engine, out: []f32, blocks: usize) void {
    var buses: OutputBuses = .{};
    for (0..blocks) |b| {
        eng.process_multi(&buses, BLOCK_SIZE);
        @memcpy(out[2 * b * BLOCK_SIZE ..][0..BLOCK_SIZE], buses.buses[0][0][0..BLOCK_SIZE]);
        @memcpy(out[(2 * b + 1) * BLOCK_SIZE ..][0..BLOCK_SIZE], buses.buses[0][1][0..BLOCK_SIZE]);
    }
}

test "layers: layer B alone sounds as layer A alone with the same parameters, its effects and place included (AC-1, AC-2)" {
    const a = try create_test_engine();
    defer destroy_test_engine(a);
    const b = try create_test_engine();
    defer destroy_test_engine(b);
    layer_patch(a, 0);
    layer_patch(b, 1);
    set_layer(b, 1, .layer_on, 1.0);
    set_layer(b, 0, .layer_on, 0.0);
    // Both come in fresh: a layer that starts to run puts its filter glides
    // on their values (B here), and layer A, which ran from the engine's
    // start, would glide there from the defaults it was made with.
    a.part_at(0).rest_snap_pending = true;
    var out: [2][2 * 200 * BLOCK_SIZE]f32 = undefined;
    // A block to take the parameters, then a note, then its release and the tails.
    for ([_]*Engine{ a, b }) |eng| {
        var buses: OutputBuses = .{};
        eng.process_multi(&buses, BLOCK_SIZE);
        eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
    }
    render_blocks(a, out[0][0 .. 2 * 80 * BLOCK_SIZE], 80);
    render_blocks(b, out[1][0 .. 2 * 80 * BLOCK_SIZE], 80);
    for ([_]*Engine{ a, b }) |eng| eng.handle_midi_event(&[_]u8{ 0x80, 57, 0 });
    render_blocks(a, out[0][2 * 80 * BLOCK_SIZE ..], 120);
    render_blocks(b, out[1][2 * 80 * BLOCK_SIZE ..], 120);
    // The voice is layer B's, and layer A ran without one.
    var peak: f32 = 0.0;
    var differing: usize = 0;
    for (out[0], out[1]) |x, y| {
        peak = @max(peak, @abs(x));
        if (x != y) differing += 1;
    }
    try std.testing.expect(peak > 0.01);
    try std.testing.expectEqual(@as(usize, 0), differing);
}

test "layers: a control of layer B changes layer B and nothing of layer A (AC-2)" {
    const plain = try create_test_engine();
    defer destroy_test_engine(plain);
    const turned = try create_test_engine();
    defer destroy_test_engine(turned);
    for ([_]*Engine{ plain, turned }) |eng| {
        layer_patch(eng, 0);
        layer_patch(eng, 1);
        set_layer(eng, 1, .layer_on, 1.0);
        // A plays the low keys, B the high ones.
        set_layer(eng, 0, .layer_key_high, 59.0);
        set_layer(eng, 1, .layer_key_low, 60.0);
    }
    set_layer(turned, 1, .filter_cutoff, 3000.0);
    set_layer(turned, 1, .fx_reverb_mix, 0.0);
    var buses: OutputBuses = .{};
    for ([_]*Engine{ plain, turned }) |eng| eng.process_multi(&buses, BLOCK_SIZE);
    // Layer A alone: the same in both.
    for ([_]*Engine{ plain, turned }) |eng| eng.handle_midi_event(&[_]u8{ 0x90, 45, 100 });
    var low: [2][2 * 60 * BLOCK_SIZE]f32 = undefined;
    render_blocks(plain, &low[0], 60);
    render_blocks(turned, &low[1], 60);
    for (low[0], low[1]) |x, y| try std.testing.expectEqual(x, y);
    // Layer B: not the same.
    for ([_]*Engine{ plain, turned }) |eng| eng.handle_midi_event(&[_]u8{ 0x90, 72, 100 });
    var high: [2][2 * 60 * BLOCK_SIZE]f32 = undefined;
    render_blocks(plain, &high[0], 60);
    render_blocks(turned, &high[1], 60);
    var energy: f64 = 0.0;
    for (high[0], high[1]) |x, y| energy += (x - y) * (x - y);
    try std.testing.expect(energy > 1e-3);
}

test "layers: two layers on one key sound as the sum of each alone (AC-3, layered)" {
    var engines: [3]*Engine = undefined;
    for (&engines) |*eng| eng.* = try create_test_engine();
    defer for (engines) |eng| destroy_test_engine(eng);
    // 0: both layers; 1: A alone; 2: B alone (as layer B, A off).
    for (engines, 0..) |eng, i| {
        layer_patch(eng, 0);
        layer_patch(eng, 1);
        set_layer(eng, 1, .osc1_engine, 3.0);
        set_layer(eng, 1, .master_pan, 0.6);
        set_layer(eng, 1, .layer_level, 0.7);
        set_layer(eng, 1, .layer_on, if (i == 1) 0.0 else 1.0);
        if (i == 2) set_layer(eng, 0, .layer_on, 0.0);
        // The drift walks each voice of the pool its own way: with both
        // layers B takes the second voice, alone the first.
        for (0..2) |layer| set_layer(eng, layer, .drift_amount, 0.0);
    }
    var out: [3][2 * 120 * BLOCK_SIZE]f32 = undefined;
    for (engines, 0..) |eng, i| {
        var buses: OutputBuses = .{};
        eng.process_multi(&buses, BLOCK_SIZE);
        eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
        render_blocks(eng, &out[i], 120);
    }
    var peak: f32 = 0.0;
    var worst: f32 = 0.0;
    for (out[0], out[1], out[2]) |both, a, b| {
        peak = @max(peak, @abs(both));
        worst = @max(worst, @abs(both - (a + b)));
    }
    try std.testing.expect(peak > 0.01);
    // The master EQ and volume are linear; only the rounding of the sum differs.
    try std.testing.expect(worst <= peak * 1e-5);
}

test "layers: keys and velocities choose the layers, and a key is let go where it was struck (AC-3, split)" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    set_layer(eng, 1, .layer_on, 1.0);
    set_layer(eng, 2, .layer_on, 1.0);
    set_layer(eng, 0, .layer_key_high, 59.0);
    set_layer(eng, 1, .layer_key_low, 60.0);
    // Layer C: the hard strokes only, on every key.
    set_layer(eng, 2, .layer_vel_low, 100.0);
    for (0..3) |layer| set_layer(eng, layer, .env_release, 2.0);
    var buses: OutputBuses = .{};
    eng.process_multi(&buses, BLOCK_SIZE);
    const layers_of = struct {
        fn of(e: *Engine, note: u7) u8 {
            var layers: u8 = 0;
            for (&e.voice_pool.hot, &e.voice_pool.cold) |*hot, *cold| {
                for (0..voice.CHUNK_SIZE) |s| {
                    if (hot.active[s] and cold.note[s] == note and hot.env_stage[s] != .release and hot.env_stage[s] != .choke)
                        layers |= @as(u8, 1) << @intCast(cold.layer[s]);
                }
            }
            return layers;
        }
    }.of;
    eng.handle_midi_event(&[_]u8{ 0x90, 48, 80 });
    eng.handle_midi_event(&[_]u8{ 0x90, 72, 80 });
    eng.handle_midi_event(&[_]u8{ 0x90, 74, 120 });
    eng.process_multi(&buses, BLOCK_SIZE);
    try std.testing.expectEqual(@as(u8, 0b001), layers_of(eng, 48));
    try std.testing.expectEqual(@as(u8, 0b010), layers_of(eng, 72));
    try std.testing.expectEqual(@as(u8, 0b110), layers_of(eng, 74));
    // The ranges change while the keys are down: the note-off still finds
    // the layers the note-on went to.
    set_layer(eng, 1, .layer_key_low, 0.0);
    set_layer(eng, 2, .layer_vel_low, 1.0);
    eng.process_multi(&buses, BLOCK_SIZE);
    for ([_]u8{ 48, 72, 74 }) |note| eng.handle_midi_event(&[_]u8{ 0x80, note, 0 });
    eng.process_multi(&buses, BLOCK_SIZE);
    for ([_]u7{ 48, 72, 74 }) |note| try std.testing.expectEqual(@as(u8, 0), layers_of(eng, note));
}

test "layers: a layer switched off takes no new notes, rings out, and then is not run (AC-3)" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    set_layer(eng, 1, .layer_on, 1.0);
    set_layer(eng, 1, .env_release, 0.2);
    set_layer(eng, 1, .fx_reverb_mix, 0.3);
    var buses: OutputBuses = .{};
    eng.process_multi(&buses, BLOCK_SIZE);
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    for (0..20) |_| eng.process_multi(&buses, BLOCK_SIZE);
    try std.testing.expect(eng.voice_manager.layers_active() & 0b10 != 0);
    set_layer(eng, 1, .layer_on, 0.0);
    eng.process_multi(&buses, BLOCK_SIZE);
    // Its voice goes into its release, not out at once.
    var stage: ?voice.EnvStage = null;
    for (&eng.voice_pool.hot, &eng.voice_pool.cold) |*hot, *cold| {
        for (0..voice.CHUNK_SIZE) |s| {
            if (hot.active[s] and cold.layer[s] == 1) stage = hot.env_stage[s];
        }
    }
    try std.testing.expectEqual(@as(?voice.EnvStage, .release), stage);
    // A new note goes to layer A only.
    eng.handle_midi_event(&[_]u8{ 0x90, 64, 100 });
    eng.process_multi(&buses, BLOCK_SIZE);
    for (&eng.voice_pool.hot, &eng.voice_pool.cold) |*hot, *cold| {
        for (0..voice.CHUNK_SIZE) |s| {
            if (hot.active[s] and cold.note[s] == 64) try std.testing.expectEqual(@as(u8, 0), cold.layer[s]);
        }
    }
    eng.handle_midi_event(&[_]u8{ 0x80, 64, 0 });
    // Its tail rings, then it stops running.
    var blocks: usize = 0;
    while (eng.part_at(1).ran and blocks < 20000) : (blocks += 1) eng.process_multi(&buses, BLOCK_SIZE);
    try std.testing.expect(!eng.part_at(1).ran);
    std.debug.print("\n[WP-499] layer B switched off: it stopped running {d} blocks ({d:.2} s) later\n", .{ blocks, @as(f64, @floatFromInt(blocks * BLOCK_SIZE)) / 44100.0 });
    try std.testing.expect(blocks > 40);
}

test "layers: the level of a layer" {
    var engines: [2]*Engine = undefined;
    for (&engines) |*eng| eng.* = try create_test_engine();
    defer for (engines) |eng| destroy_test_engine(eng);
    for (engines) |eng| set_layer(eng, 0, .layer_level, 1.0);
    set_layer(engines[1], 0, .layer_level, 0.5);
    var out: [2][2 * 40 * BLOCK_SIZE]f32 = undefined;
    for (engines, 0..) |eng, i| {
        var buses: OutputBuses = .{};
        eng.process_multi(&buses, BLOCK_SIZE);
        eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
        render_blocks(eng, &out[i], 40);
    }
    var peak: f32 = 0.0;
    for (out[0], out[1]) |full, half| {
        peak = @max(peak, @abs(full));
        try std.testing.expectApproxEqAbs(full * 0.5, half, 1e-6);
    }
    try std.testing.expect(peak > 0.01);
}

test "layers: the live source of a layer holds its own sound and nothing of the others" {
    // What the granular and spectral engines of a
    // layer play back from the instrument is that layer.
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    set_layer(eng, 1, .layer_on, 1.0);
    set_layer(eng, 1, .layer_key_low, 100.0);
    eng.prepare_realtime();
    var buses: OutputBuses = .{};
    eng.process_multi(&buses, BLOCK_SIZE);
    // A key for layer A only.
    eng.handle_midi_event(&[_]u8{ 0x90, 57, 110 });
    for (0..20) |_| eng.process_multi(&buses, BLOCK_SIZE);
    try std.testing.expect(eng.part_at(0).live_write_pos > 0);
    try std.testing.expectEqual(@as(u32, 0), eng.part_at(1).live_write_pos);
    try std.testing.expectEqualSlices(f32, &eng.granular_seed, &eng.part_at(1).live_source);
    // A key for layer B: now B's has its sound, and A's goes on with A's.
    const a_at = eng.part_at(0).live_write_pos;
    eng.handle_midi_event(&[_]u8{ 0x90, 105, 110 });
    for (0..20) |_| eng.process_multi(&buses, BLOCK_SIZE);
    try std.testing.expect(eng.part_at(1).live_write_pos > 0);
    try std.testing.expect(eng.part_at(0).live_write_pos > a_at);
}

test "layers: the live source holds every sample of a layer that sounds, however soft" {
    // Samples under the level of silence were left out one by one, so a sine
    // lost some at its zero crossings, the more the softer it was. One that is
    // missing turns the sine by a step, 0.063 of the peak here.
    for ([_]f64{ 0.5, 0.005 }) |level| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, 0.0);
        eng.param_state.set_param(.osc1_level, level);
        eng.param_state.set_param(.env_sustain, 1.0);
        eng.prepare_realtime();
        var buses: OutputBuses = .{};
        eng.process_multi(&buses, BLOCK_SIZE);
        eng.handle_midi_event(&[_]u8{ 0x90, 69, 110 });
        for (0..200) |_| eng.process_multi(&buses, BLOCK_SIZE);
        const from = eng.part_at(0).live_write_pos + eng.part_at(0).live_recorder.count;
        for (0..200) |_| eng.process_multi(&buses, BLOCK_SIZE);
        const to = eng.part_at(0).live_write_pos;
        // The silent ones at the very end wait for what comes after them.
        try std.testing.expectEqual(@as(u32, 200 * BLOCK_SIZE), to + eng.part_at(0).live_recorder.count - from);
        const x = eng.part_at(0).live_source[from..to];
        const turn = 2.0 * @cos(std.math.tau * 440.0 / 44100.0);
        var peak: f64 = 0.0;
        var off: f64 = 0.0;
        for (1..x.len - 1) |i| {
            peak = @max(peak, @abs(x[i]));
            off = @max(off, @abs(@as(f64, x[i + 1]) - turn * x[i] + x[i - 1]));
        }
        std.debug.print("\nlive source: a sine of {d:.5}, {d:.6} of the peak beside itself\n", .{ peak, off / peak });
        try std.testing.expect(peak > 1e-4);
        try std.testing.expect(off < 0.01 * peak);
    }
}

test "layers: the recorder of a layer that stops running is shown at rest, not where it stood (WP-499)" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    var buses: OutputBuses = .{};
    const b = eng.layer_state(1);
    for (0..param.MOD_REC_KNOTS) |knot| {
        const when: f64 = if (knot == 0) 0.0 else 1.0;
        inline for (0..3) |field| b.set_param(@enumFromInt(param.MOD_REC_BASE + 3 * knot + field), when);
    }
    set_layer(eng, 1, .rec_length, 1.0);
    set_layer(eng, 1, .rec_loop, 1.0);
    set_layer(eng, 1, .rec_play, 1.0);
    set_layer(eng, 1, .layer_on, 1.0);
    for (0..40) |_| eng.process_multi(&buses, BLOCK_SIZE);
    const playing: f32 = @bitCast(eng.rec_phase_of(1).load(.acquire));
    try std.testing.expect(playing > 0.0 and playing < 1.0);
    // Switched off: nothing of it sounds, it stops running, and its
    // recorder is shown as resting (the UI shows the macros then).
    set_layer(eng, 1, .layer_on, 0.0);
    for (0..20) |_| eng.process_multi(&buses, BLOCK_SIZE);
    try std.testing.expect(!eng.part_at(1).ran);
    try std.testing.expectEqual(@as(f32, -1.0), @as(f32, @bitCast(eng.rec_phase_of(1).load(.acquire))));
    // Layer A's recorder, which never played, rests as well.
    try std.testing.expectEqual(@as(f32, -1.0), @as(f32, @bitCast(eng.rec_phase_of(0).load(.acquire))));
}

test "layers: with nothing sounding in any layer the engine rests" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    set_layer(eng, 1, .layer_on, 1.0);
    set_layer(eng, 3, .layer_on, 1.0);
    var buses: OutputBuses = .{};
    eng.process_multi(&buses, BLOCK_SIZE);
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    for (0..20) |_| eng.process_multi(&buses, BLOCK_SIZE);
    eng.handle_midi_event(&[_]u8{ 0x80, 60, 0 });
    var blocks: usize = 0;
    while (!eng.last_block_idle and blocks < 20000) : (blocks += 1) eng.process_multi(&buses, BLOCK_SIZE);
    try std.testing.expect(eng.last_block_idle);
}

test "WP-134 AC-1: layer on bus 3 routes output only to bus 3" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    eng.set_outputs_in_use(OUTPUT_BUS_COUNT);
    set_layer(eng, 0, .layer_output, 3.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });

    var output_buses: OutputBuses = .{};
    eng.process_multi(&output_buses, BLOCK_SIZE);

    try expect_only_bus_has_signal(&output_buses, 3);
}

test "WP-134 AC-2: main bus contains default output" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });

    var output_buses: OutputBuses = .{};
    eng.process_multi(&output_buses, BLOCK_SIZE);

    try expect_only_bus_has_signal(&output_buses, 0);
}

test "WP-134 AC-3: clear_all resets all output buses" {
    var output_buses: OutputBuses = .{};
    for (0..OUTPUT_BUS_COUNT) |bus_idx| {
        for (0..BLOCK_SIZE) |i| {
            output_buses.buses[bus_idx][0][i] = 1.0;
            output_buses.buses[bus_idx][1][i] = -1.0;
        }
    }

    output_buses.clear_all();

    for (output_buses.buses) |bus| {
        for (bus[0]) |sample| {
            try std.testing.expectEqual(@as(f32, 0.0), sample);
        }
        for (bus[1]) |sample| {
            try std.testing.expectEqual(@as(f32, 0.0), sample);
        }
    }
}

test "WP-134 AC-N1: an output that is none, or one the host does not take, keeps the layer on the main one (#537)" {
    for ([_]f64{ 99.0, -3.0, std.math.nan(f64), 8.0 }, [_]u32{ OUTPUT_BUS_COUNT, OUTPUT_BUS_COUNT, OUTPUT_BUS_COUNT, 8 }) |asked, in_use| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.set_outputs_in_use(in_use);
        set_layer(eng, 0, .layer_output, asked);
        eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
        var output_buses: OutputBuses = .{};
        eng.process_multi(&output_buses, BLOCK_SIZE);
        try expect_only_bus_has_signal(&output_buses, 0);
    }
    // Aux 8 when the host takes all nine.
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.set_outputs_in_use(OUTPUT_BUS_COUNT);
    set_layer(eng, 0, .layer_output, 8.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
    var output_buses: OutputBuses = .{};
    eng.process_multi(&output_buses, BLOCK_SIZE);
    try expect_only_bus_has_signal(&output_buses, 8);
}

test "a layer on an output of its own takes its chain, level and place along, at the level it has in the main mix (#537)" {
    // The same patch three times: on the main output, on Aux 1, and on
    // Aux 1 at half the layer's level. The voices went straight to an aux
    // output before, past the layer's effects, level and pan.
    var energy: [3]f64 = undefined;
    for (0..3) |case| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.set_outputs_in_use(OUTPUT_BUS_COUNT);
        layer_patch(eng, 0);
        if (case > 0) set_layer(eng, 0, .layer_output, 1.0);
        if (case == 2) set_layer(eng, 0, .layer_level, 0.5);
        eng.handle_midi_event(&[_]u8{ 0x90, 57, 110 });
        var output_buses: OutputBuses = .{};
        var e: f64 = 0.0;
        for (0..40) |_| {
            eng.process_multi(&output_buses, BLOCK_SIZE);
            const bus: usize = if (case == 0) 0 else 1;
            for (output_buses.buses[bus][0], output_buses.buses[bus][1]) |l, r| e += @as(f64, l) * l + @as(f64, r) * r;
            if (case > 0) {
                for (output_buses.buses[0][0]) |x| try std.testing.expectEqual(@as(f32, 0.0), x);
            }
        }
        energy[case] = e;
    }
    std.debug.print("\n[#537] energy main {d:.4}, Aux 1 {d:.4}, Aux 1 at half level {d:.4}\n", .{ energy[0], energy[1], energy[2] });
    // On its own output as in the main mix (within 1 %: the output stage
    // of the main output leaves this level alone), and the layer's level
    // goes along: half the level, a quarter of the energy.
    try std.testing.expectApproxEqRel(energy[0], energy[1], 0.01);
    try std.testing.expectApproxEqRel(0.25 * energy[1], energy[2], 0.02);
}

test "bus switch keeps aggregate signal continuous across output buses" {
    const ref_eng = try create_test_engine();
    defer destroy_test_engine(ref_eng);

    const routed_eng = try create_test_engine();
    defer destroy_test_engine(routed_eng);

    ref_eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
    routed_eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
    routed_eng.set_outputs_in_use(OUTPUT_BUS_COUNT);
    set_layer(routed_eng, 0, .layer_output, 1.0);

    var ref_output_buses: OutputBuses = .{};
    var ref_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var ref_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var output_buses: OutputBuses = .{};

    ref_eng.process_multi(&ref_output_buses, BLOCK_SIZE);
    sum_all_buses(&ref_output_buses, &ref_l, &ref_r);
    routed_eng.process_multi(&output_buses, BLOCK_SIZE);
    try expect_bus_sum_matches_reference(&output_buses, &ref_l, &ref_r, 0.0001);
    try expect_only_bus_has_signal(&output_buses, 1);

    set_layer(routed_eng, 0, .layer_output, 2.0);
    ref_eng.process_multi(&ref_output_buses, BLOCK_SIZE);
    sum_all_buses(&ref_output_buses, &ref_l, &ref_r);
    routed_eng.process_multi(&output_buses, BLOCK_SIZE);
    try expect_bus_sum_matches_reference(&output_buses, &ref_l, &ref_r, 0.0001);
    try expect_only_bus_has_signal(&output_buses, 2);
}
