//! The engine's tests: voices, levels, master stage, buses, the plugin's guards, rest, the scopes.
//! Moved out of engine.zig unchanged (2026-11-26): a file for each part of
//! the engine, so that work on different parts does not meet at the end of
//! one file. A new test goes into the file of its part.

const builtin = @import("builtin");
const denormals = @import("../../dsp/denormals.zig");
const env_follow_mod = @import("../../dsp/env_follower.zig");
const eq_mod = @import("../../dsp/effects/eq.zig");
const error_queue_mod = @import("../../platform/error_queue.zig");
const filter = @import("../../dsp/filter.zig");
const osc_scope_mod = @import("../osc_scope.zig");
const output_stage_mod = @import("../../dsp/effects/output_stage.zig");
const param = @import("../param.zig");
const std = @import("std");
const vm = @import("../../dsp/voice_manager.zig");
const voice = @import("../../dsp/voice.zig");
const warp = @import("../../dsp/warp.zig");
const zero_pages = @import("../../platform/zero_pages.zig");

const engine_zig = @import("../engine.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;
const FM_ENGINE_PARAM_VALUE = engine_zig.FM_ENGINE_PARAM_VALUE;
const FORMANT_ENGINE_PARAM_VALUE = engine_zig.FORMANT_ENGINE_PARAM_VALUE;
const GRANULAR_ENGINE_PARAM_VALUE = engine_zig.GRANULAR_ENGINE_PARAM_VALUE;
const OutputBuses = engine_zig.OutputBuses;
const PART_COUNT = engine_zig.PART_COUNT;
const PHYSICAL_ENGINE_PARAM_VALUE = engine_zig.PHYSICAL_ENGINE_PARAM_VALUE;
const SPECTRAL_ENGINE_PARAM_VALUE = engine_zig.SPECTRAL_ENGINE_PARAM_VALUE;
const mixer_gain = engine_zig.mixer_gain;

const test_support = @import("support.zig");
const BC6_NOTES = test_support.BC6_NOTES;
const bc6_setup = test_support.bc6_setup;
const block_rate_sidebands_db = test_support.block_rate_sidebands_db;
const create_test_engine = test_support.create_test_engine;
const destroy_test_engine = test_support.destroy_test_engine;
const fx_test_engine = test_support.fx_test_engine;
const render_bus = test_support.render_bus;
const rms_of = test_support.rms_of;
const sine_level = test_support.sine_level;
const sine_test_engine = test_support.sine_test_engine;
const steepest_step = test_support.steepest_step;

test "gear on demand: plays what resetting all gear at every note start plays" {
    // Three engines get the same notes and parameters: one builds and resets
    // the gear of a voice when a note needs it, one does all of it at every
    // note start (what the engine did before), one was prepared for a
    // real-time thread. The patches walk through every piece of gear, change
    // while notes sound, and come round again when voices carry what earlier
    // notes left in them.
    const on_demand = try create_test_engine();
    defer destroy_test_engine(on_demand);
    const eager = try create_test_engine();
    defer destroy_test_engine(eager);
    eager.eager_gear = true;
    const prepared = try create_test_engine();
    defer destroy_test_engine(prepared);
    prepared.prepare_realtime();
    const engines = [_]*Engine{ on_demand, eager, prepared };

    const granular: f64 = GRANULAR_ENGINE_PARAM_VALUE;
    const spectral: f64 = SPECTRAL_ENGINE_PARAM_VALUE;
    const physical: f64 = PHYSICAL_ENGINE_PARAM_VALUE;
    const formant: f64 = FORMANT_ENGINE_PARAM_VALUE;
    const fm: f64 = FM_ENGINE_PARAM_VALUE;
    const saw: f64 = 1.0;
    const Patch = struct { osc: [3]f64, filter: f64, fold: f64 };
    const patches = [_]Patch{
        .{ .osc = .{ granular, spectral, physical }, .filter = 2.0, .fold = 0.0 }, // comb
        .{ .osc = .{ formant, fm, granular }, .filter = 3.0, .fold = 0.0 }, // formant filter
        .{ .osc = .{ saw, physical, spectral }, .filter = 0.0, .fold = 0.7 }, // oversampler
        .{ .osc = .{ spectral, formant, fm }, .filter = 2.0, .fold = 0.0 },
        .{ .osc = .{ physical, granular, saw }, .filter = 3.0, .fold = 0.0 },
    };
    for (engines) |eng| {
        eng.param_state.set_param(.osc2_level, 0.7);
        eng.param_state.set_param(.osc3_level, 0.7);
        eng.param_state.set_param(.quality_tier, 2.0);
        eng.param_state.set_param(.osc1_warp1_mode, @floatFromInt(@intFromEnum(warp.WaveWarpMode.fold) + 6));
        // One note sounds from the first block to the last: its voice meets
        // every change of patch in the middle of a note.
        eng.handle_midi_event(&[_]u8{ 0x90, 33, 90 });
    }

    var out_l: [3][BLOCK_SIZE]f32 = undefined;
    var out_r: [3][BLOCK_SIZE]f32 = undefined;
    var energy: f64 = 0.0;
    var block: usize = 0;
    var sounding: u8 = 0;
    for (0..2) |round| {
        for (patches, 0..) |patch, patch_idx| {
            // Delay and reverb through the first two patches and their tails
            // into the third: they are built at their first block, and in a
            // debug build they are most of the time of this test.
            const fx_mix: f64 = if (round == 0 and patch_idx < 2) 0.25 else 0.0;
            for (engines) |eng| {
                eng.param_state.set_param(.fx_reverb_mix, fx_mix);
                eng.param_state.set_param(.fx_delay_mix, fx_mix);
                eng.param_state.set_param(.osc1_engine, patch.osc[0]);
                eng.param_state.set_param(.osc2_engine, patch.osc[1]);
                eng.param_state.set_param(.osc3_engine, patch.osc[2]);
                eng.param_state.set_param(.filter_type, patch.filter);
                eng.param_state.set_param(.osc1_warp1_amount, patch.fold);
            }
            for (0..24) |step| {
                if (step % 4 == 0) {
                    // Two notes from a small set, so that notes repeat and voices are taken again.
                    sounding = @intCast(45 + (block * 5) % 14);
                    for (engines) |eng| {
                        eng.handle_midi_event(&[_]u8{ 0x90, sounding, 100 });
                        eng.handle_midi_event(&[_]u8{ 0x90, sounding + 7, 80 });
                    }
                }
                if (step % 4 == 2) {
                    for (engines) |eng| {
                        eng.handle_midi_event(&[_]u8{ 0x80, sounding, 0 });
                        eng.handle_midi_event(&[_]u8{ 0x80, sounding + 7, 0 });
                    }
                }
                for (engines, 0..) |eng, index| eng.process(&out_l[index], &out_r[index], BLOCK_SIZE);
                for (1..engines.len) |index| {
                    try std.testing.expectEqualSlices(f32, &out_l[0], &out_l[index]);
                    try std.testing.expectEqualSlices(f32, &out_r[0], &out_r[index]);
                }
                for (out_l[0]) |v| energy += @as(f64, v) * v;
                block += 1;
            }
        }
    }
    try std.testing.expect(energy > 1.0);

    // The first engine built what its notes used and nothing else.
    var built: usize = 0;
    var built_eager: usize = 0;
    for (on_demand.gear_made, eager.gear_made, prepared.gear_made) |lazy_bits, eager_bits, prepared_bits| {
        built += @popCount(lazy_bits);
        built_eager += @popCount(eager_bits);
        try std.testing.expectEqual(@as(u16, 0xFFFF), prepared_bits);
        try std.testing.expectEqual(@as(u16, 0), lazy_bits & ~eager_bits);
    }
    try std.testing.expect(built > 0);
    try std.testing.expect(built < built_eager);
}

test "a new engine touches little memory; prepare_realtime makes all of it resident" {
    // Where the kernel hands out 2 MB pages for any touch, residency says nothing.
    var thp_buf: [128]u8 = undefined;
    if (std.fs.cwd().readFile("/sys/kernel/mm/transparent_hugepage/enabled", &thp_buf)) |setting| {
        if (std.mem.indexOf(u8, setting, "[always]") != null) return error.SkipZigTest;
    } else |_| {}

    const eng = try Engine.create(std.testing.allocator, 48_000.0);
    defer eng.destroy(std.testing.allocator);
    const after_create = zero_pages.resident_bytes(Engine, eng);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    for (0..8) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    const after_note = zero_pages.resident_bytes(Engine, eng);
    eng.prepare_realtime();
    const after_prepare = zero_pages.resident_bytes(Engine, eng);
    std.debug.print("\n[WP-090] engine of {d} kB: {d} kB resident after create, {d} kB after a note, {d} kB after prepare_realtime\n", .{
        @sizeOf(Engine) / 1024, after_create / 1024, after_note / 1024, after_prepare / 1024,
    });
    // What create writes decides what it costs: 0.9 us per page on the appliance.
    try std.testing.expect(after_create <= 512 * 1024);
    try std.testing.expect(after_prepare >= @sizeOf(Engine));
}

test "a new engine plays its first note on the values set before it, no sweep from the defaults" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    // Set before the first block, the note in it: a bounce from sample 0, a
    // plugin playing as the project loads.
    eng.param_state.set_param(.filter_cutoff, 300.0);
    eng.param_state.set_param(.osc1_warp1_amount, 0.6);
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    var output_buses: OutputBuses = .{};
    eng.process_multi(&output_buses, BLOCK_SIZE);
    const part = &eng.parts[0];
    try std.testing.expectEqual(part.cutoff_smoother.target, part.cutoff_smoother.current);
    try std.testing.expectEqual(part.warp_smoothers[0][0].target, part.warp_smoothers[0][0].current);
    // A change while the note sounds still glides.
    eng.param_state.set_param(.filter_cutoff, 3000.0);
    eng.process_multi(&output_buses, BLOCK_SIZE);
    try std.testing.expect(part.cutoff_smoother.current != part.cutoff_smoother.target);
}

test "at rest: silence, and the note after it is the note without the rest" {
    const rested = try create_test_engine();
    defer destroy_test_engine(rested);
    const reference = try create_test_engine();
    defer destroy_test_engine(reference);
    reference.allow_idle = false;

    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var ref_l: [BLOCK_SIZE]f32 = undefined;
    var ref_r: [BLOCK_SIZE]f32 = undefined;
    // Odd block lengths, as a host delivers them between automation points.
    const lengths = [_]u32{ 128, 8, 64, 128, 3, 128, 128, 17, 128 };
    var idle_blocks: usize = 0;
    for (0..40) |round| {
        const n = lengths[round % lengths.len];
        rested.process(&out_l, &out_r, n);
        reference.process(&ref_l, &ref_r, n);
        if (rested.last_block_idle) idle_blocks += 1;
        for (out_l[0..n], out_r[0..n]) |l, r| {
            try std.testing.expectEqual(@as(f32, 0.0), l);
            try std.testing.expectEqual(@as(f32, 0.0), r);
        }
    }
    try std.testing.expect(idle_blocks >= 38); // all but the first blocks
    try std.testing.expect(!reference.last_block_idle);
    const ref_lfo = &reference.part_at(0).lfo_pool.lfos[0];
    const rested_lfo = &rested.part_at(0).lfo_pool.lfos[0];
    try std.testing.expectEqual(ref_lfo.phase, rested_lfo.phase);

    // The note that ends the rest sounds as if there had been none.
    rested.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
    reference.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
    var energy: f64 = 0.0;
    for (0..24) |_| {
        rested.process(&out_l, &out_r, BLOCK_SIZE);
        reference.process(&ref_l, &ref_r, BLOCK_SIZE);
        try std.testing.expect(!rested.last_block_idle);
        try std.testing.expectEqualSlices(f32, &ref_l, &out_l);
        try std.testing.expectEqualSlices(f32, &ref_r, &out_r);
        for (out_l) |v| energy += @as(f64, v) * v;
    }
    try std.testing.expect(energy > 1.0);
}

test "at rest: the end of a note and what follows it sound as without the shortcut" {
    // A note ends, the engine goes to rest, parameters keep arriving (a UI
    // sends them all the time), another note follows. Every sample equals
    // that of an engine that renders each block in full: going to rest must
    // not cut anything short, and waking must not bring anything back.
    const rested = try create_test_engine();
    defer destroy_test_engine(rested);
    const reference = try create_test_engine();
    defer destroy_test_engine(reference);
    reference.allow_idle = false;
    const engines = [_]*Engine{ rested, reference };

    var out_l: [2][BLOCK_SIZE]f32 = undefined;
    var out_r: [2][BLOCK_SIZE]f32 = undefined;
    var idle_blocks: usize = 0;
    var loudest_after_note: f32 = 0.0;
    for (engines) |eng| {
        eng.param_state.set_param(.osc2_level, 0.6);
        eng.param_state.set_param(.osc2_engine, 2.0);
        eng.handle_midi_event(&[_]u8{ 0x90, 45, 110 });
    }
    for (0..700) |block| {
        if (block == 40) for (engines) |eng| eng.handle_midi_event(&[_]u8{ 0x80, 45, 0 });
        // Parameters of every kind while the release runs and during the rest.
        if (block >= 60 and block % 37 == 0) {
            const value: f64 = @floatFromInt(block % 5);
            for (engines) |eng| {
                eng.param_state.set_param(.filter_cutoff, 800.0 + 300.0 * value);
                eng.param_state.set_param(.osc1_level, 0.5 + 0.1 * value);
                eng.param_state.set_param(.master_volume, 0.6 + 0.05 * value);
            }
        }
        if (block == 600) for (engines) |eng| eng.handle_midi_event(&[_]u8{ 0x90, 52, 100 });
        for (engines, 0..) |eng, index| eng.process(&out_l[index], &out_r[index], BLOCK_SIZE);
        try std.testing.expectEqualSlices(f32, &out_l[1], &out_l[0]);
        try std.testing.expectEqualSlices(f32, &out_r[1], &out_r[0]);
        if (rested.last_block_idle) idle_blocks += 1;
        if (block > 300 and block < 600) {
            for (out_l[0]) |v| loudest_after_note = @max(loudest_after_note, @abs(v));
        }
    }
    try std.testing.expect(idle_blocks > 200);
    try std.testing.expectEqual(@as(f32, 0.0), loudest_after_note);
}

test "at rest: a parameter change keeps it, an effect with a tail ends it" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for (0..4) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expect(eng.last_block_idle);

    // A parameter from the UI thread, one from the audio thread (automation
    // of the host): still at rest.
    eng.param_state.set_param(.filter_cutoff, 2500.0);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expect(eng.last_block_idle);
    eng.set_param_rt(@intFromEnum(param.ParamID.filter_resonance), 0.3);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expect(eng.last_block_idle);
    // What a note reads when it starts is up to date as well.
    eng.param_state.set_param(.osc1_phase_mode, 1.0);
    eng.set_param_rt(@intFromEnum(param.ParamID.lfo_rate), 7.5);
    eng.process(&out_l, &out_r, 16);
    try std.testing.expect(eng.last_block_idle);
    try std.testing.expectEqual(@as(u8, 1), @as(u8, eng.voice_manager.phase_modes[0][0]));
    const lfo = &eng.part_at(0).lfo_pool.lfos[0];
    try std.testing.expectEqual(@as(f32, 7.5), lfo.rate);

    // The note that ends the rest starts on the new filter values: the
    // smoothers stand on them instead of gliding there from the old ones.
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expect(!eng.last_block_idle);
    try std.testing.expectApproxEqAbs(std.math.log2(@as(f32, 2500.0)), eng.part_at(0).cutoff_smoother.current, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), eng.part_at(0).reso_smoother.current, 1e-6);
    // Note off; once the release has ended the engine rests again.
    eng.handle_midi_event(&[_]u8{ 0x80, 60, 0 });
    for (0..1200) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expect(eng.last_block_idle);

    // A delay or a reverb may still hold what was played: no rest while one is on.
    eng.param_state.set_param(.fx_delay_mix, 0.3);
    for (0..6) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expect(!eng.last_block_idle);
    eng.param_state.set_param(.fx_delay_mix, 0.0);
    eng.param_state.set_param(.fx_reverb_mix, 0.2);
    for (0..6) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expect(!eng.last_block_idle);
    eng.param_state.set_param(.fx_reverb_mix, 0.0);
    // The chorus fades out first (about a quarter of a second), then rests.
    eng.param_state.set_param(.fx_chorus_mix, 0.5);
    for (0..6) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expect(!eng.last_block_idle);
    eng.param_state.set_param(.fx_chorus_mix, 0.0);
    for (0..200) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expect(eng.last_block_idle);
}

fn render_stereo_note(eng: *Engine, blocks: usize, sum_sq_l: *f64, sum_sq_r: *f64) void {
    var out_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var out_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 127 });
    for (0..8) |_| eng.process(&out_l, &out_r, BLOCK_SIZE); // let the pan ramp settle
    sum_sq_l.* = 0.0;
    sum_sq_r.* = 0.0;
    for (0..blocks) |_| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (out_l, out_r) |l, r| {
            sum_sq_l.* += @as(f64, l) * @as(f64, l);
            sum_sq_r.* += @as(f64, r) * @as(f64, r);
        }
    }
}

test "master balance starts at unity in a new engine" {
    // Real constructor, not the test helper: the first block must not ramp
    // the output up from an uninitialised gain.
    const eng = try Engine.create(std.testing.allocator, 48_000.0);
    defer eng.destroy(std.testing.allocator);
    try std.testing.expectEqual(@as(f32, 1.0), eng.part_at(0).balance_l);
    try std.testing.expectEqual(@as(f32, 1.0), eng.part_at(0).balance_r);

    const helper = try create_test_engine();
    defer destroy_test_engine(helper);
    try std.testing.expectEqual(@as(f32, 1.0), helper.part_at(0).balance_l);
    try std.testing.expectEqual(@as(f32, 1.0), helper.part_at(0).balance_r);
}

test "master pan balances the stereo output" {
    var centre_l: f64 = 0.0;
    var centre_r: f64 = 0.0;
    var left_l: f64 = 0.0;
    var left_r: f64 = 0.0;
    var right_l: f64 = 0.0;
    var right_r: f64 = 0.0;
    var half_l: f64 = 0.0;
    var half_r: f64 = 0.0;

    const centre = try create_test_engine();
    defer destroy_test_engine(centre);
    render_stereo_note(centre, 16, &centre_l, &centre_r);

    const left = try create_test_engine();
    defer destroy_test_engine(left);
    left.param_state.set_param(.master_pan, -1.0);
    render_stereo_note(left, 16, &left_l, &left_r);

    const right = try create_test_engine();
    defer destroy_test_engine(right);
    right.param_state.set_param(.master_pan, 1.0);
    render_stereo_note(right, 16, &right_l, &right_r);

    const half = try create_test_engine();
    defer destroy_test_engine(half);
    half.param_state.set_param(.master_pan, 0.5);
    render_stereo_note(half, 16, &half_l, &half_r);

    try std.testing.expect(centre_l > 0.0 and centre_r > 0.0);
    // Hard left: left unchanged, right silent. Hard right: mirrored.
    try std.testing.expectApproxEqRel(centre_l, left_l, 1e-6);
    try std.testing.expect(left_r < centre_r * 1e-9);
    try std.testing.expectApproxEqRel(centre_r, right_r, 1e-6);
    try std.testing.expect(right_l < centre_l * 1e-9);
    // Half right: right unchanged, left at cos(45 deg) -> half the energy.
    try std.testing.expectApproxEqRel(centre_r, half_r, 1e-6);
    try std.testing.expectApproxEqRel(centre_l * 0.5, half_l, 1e-3);
}

test "master pan moves without a step in the output gain" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    var out_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var out_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 127 });
    for (0..8) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);

    eng.param_state.set_param(.master_pan, 1.0);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    // The block in which the pan changes ramps: the balance gain must have
    // reached the target exactly at its end and not before.
    try std.testing.expectEqual(@as(f32, 1.0), eng.part_at(0).balance_r);
    try std.testing.expect(@abs(eng.part_at(0).balance_l) < 1e-6);
    // What the block made leaves as many samples later as the line of the
    // output stage is long.
    const late = output_stage_mod.LATENCY;
    var early_energy: f64 = 0.0;
    for (out_l[late..][0 .. BLOCK_SIZE / 4]) |sample| early_energy += @as(f64, sample) * @as(f64, sample);
    try std.testing.expect(early_energy > 0.0); // left channel still audible early in the ramp

    eng.process(&out_l, &out_r, BLOCK_SIZE);
    for (out_l[late..]) |sample| try std.testing.expect(@abs(sample) < 1e-6);
}

test "master pan: the ramp falls evenly over the whole block, without a step anywhere (#538, B13)" {
    // The test before checked the first quarter and where it ends: a step
    // anywhere in samples 32 to 127 passed.
    const panned = try create_test_engine();
    defer destroy_test_engine(panned);
    const still = try create_test_engine();
    defer destroy_test_engine(still);
    var pl: [BLOCK_SIZE]f32 = undefined;
    var pr: [BLOCK_SIZE]f32 = undefined;
    var sl: [BLOCK_SIZE]f32 = undefined;
    var sr_buf: [BLOCK_SIZE]f32 = undefined;
    for ([_]*Engine{ panned, still }) |eng| eng.handle_midi_event(&[_]u8{ 0x90, 60, 127 });
    for (0..8) |_| {
        panned.process(&pl, &pr, BLOCK_SIZE);
        still.process(&sl, &sr_buf, BLOCK_SIZE);
    }
    panned.param_state.set_param(.master_pan, 1.0);
    // The block of the ramp leaves as many samples later as the line of
    // the output stage is long: its end is the beginning of the next.
    const late = output_stage_mod.LATENCY;
    var ramp_l: [2 * BLOCK_SIZE]f32 = undefined;
    var still_l: [2 * BLOCK_SIZE]f32 = undefined;
    for (0..2) |block| {
        panned.process(&pl, &pr, BLOCK_SIZE);
        still.process(&sl, &sr_buf, BLOCK_SIZE);
        ramp_l[block * BLOCK_SIZE ..][0..BLOCK_SIZE].* = pl;
        still_l[block * BLOCK_SIZE ..][0..BLOCK_SIZE].* = sl;
    }
    // The left gain, sample by sample, where the left channel carries enough;
    // a step is counted per sample of distance (samples near a zero
    // crossing are left out).
    var last: f32 = 1.0;
    var last_at: usize = 0;
    var steepest: f32 = 0.0;
    var seen: usize = 0;
    for (ramp_l[late..][0..BLOCK_SIZE], still_l[late..][0..BLOCK_SIZE], 0..) |a, b, i| {
        if (@abs(b) < 0.02) continue;
        const gain = a / b;
        try std.testing.expect(gain <= last + 1e-4);
        const apart: f32 = @floatFromInt(@max(1, i - last_at));
        steepest = @max(steepest, (last - gain) / apart);
        last = gain;
        last_at = i;
        seen += 1;
    }
    std.debug.print("\n[#538 B13] {d} samples judged, steepest fall {d:.4} a sample, last gain {d:.5}", .{ seen, steepest, last });
    try std.testing.expect(seen > BLOCK_SIZE / 2);
    // From 1 to 0 over 128 samples is 0.008 a sample, 0.012 at its steepest
    // with the pan law: a step stands out at 0.03.
    try std.testing.expect(steepest < 0.03);
    try std.testing.expect(last < 0.1);
}

test "AC-1: engine produces output with 1 active voice" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 }); // A4, max velocity

    var out_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var out_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    eng.process(&out_l, &out_r, BLOCK_SIZE);

    // At least one sample must be non-zero
    var has_output = false;
    for (out_l) |s| {
        if (s != 0.0) {
            has_output = true;
            break;
        }
    }
    try std.testing.expect(has_output);
}

test "AC-2: engine silence when idle (0 active voices)" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    var out_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var out_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    eng.process(&out_l, &out_r, BLOCK_SIZE);

    for (out_l) |s| {
        try std.testing.expectEqual(@as(f32, 0.0), s);
    }
    for (out_r) |s| {
        try std.testing.expectEqual(@as(f32, 0.0), s);
    }
}

test "AC-4: output bounded [-1, 1] with single voice" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });

    // Process several blocks to go through attack
    for (0..10) |_| {
        var out_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
        var out_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
        eng.process(&out_l, &out_r, BLOCK_SIZE);

        for (out_l) |s| {
            try std.testing.expect(s >= -1.0 and s <= 1.0);
        }
        for (out_r) |s| {
            try std.testing.expect(s >= -1.0 and s <= 1.0);
        }
    }
}

test "MIDI note on/off cycle: sound then silence" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    // Note on
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });

    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;

    // Process a few blocks to get sound
    for (0..5) |_| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
    }

    // Verify we have output
    var has_output = false;
    for (out_l) |s| {
        if (s != 0.0) {
            has_output = true;
            break;
        }
    }
    try std.testing.expect(has_output);

    // Note off
    eng.handle_midi_event(&[_]u8{ 0x80, 60, 0 });

    // Process enough blocks for release to complete (300ms release @ 44.1kHz / 128 ≈ 103 blocks)
    for (0..200) |_| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
    }

    // Voice should be inactive now (envelope reached idle)
    try std.testing.expectEqual(@as(u32, 0), eng.voice_manager.active_count());
}

test "voice stealing produces output" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    // Fill every voice of the pool.
    sound_of_a_in_every_layer(eng);
    for (0..voice.MAX_VOICES) |i| strike_note(eng, i, 100);
    try std.testing.expectEqual(@as(u32, voice.MAX_VOICES), eng.voice_manager.active_count());

    // The 129th note (a key that is held already, struck harder) gets a voice.
    eng.handle_midi_event(&[_]u8{ 0x90, 72, 127 });

    var out_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var out_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    eng.process(&out_l, &out_r, BLOCK_SIZE);

    var has_output = false;
    for (out_l) |s| {
        if (s != 0.0) {
            has_output = true;
            break;
        }
    }
    try std.testing.expect(has_output);
    var sounding_new: u32 = 0;
    for (&eng.voice_pool.hot, &eng.voice_pool.cold) |*hot, *cold| {
        for (0..voice.CHUNK_SIZE) |si| {
            if (hot.active[si] and cold.note[si] == 72 and cold.velocity[si] == 127 and hot.env_stage[si] != .choke) sounding_new += 1;
        }
    }
    try std.testing.expectEqual(@as(u32, 1), sounding_new);
    // The voices that gave way are gone: the four oldest, which made room
    // while the pool filled up (one of them is the voice the new note has),
    // and the first note of key 72. None of them had sounded yet. (A voice
    // used to be taken as it was, and the count stayed at 128.)
    try std.testing.expectEqual(@as(u32, voice.MAX_VOICES - vm.VOICE_RESERVE), eng.voice_manager.active_count());
}

test "stereo output: one oscillator and two at pan 0 are mono, two pans apart are wide (#122)" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    eng.handle_midi_event(&[_]u8{ 0x90, 69, 100 });

    var out_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var out_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    eng.process(&out_l, &out_r, BLOCK_SIZE);

    var single_found_spread = false;
    var mono_energy: f32 = 0.0;
    for (out_l, out_r) |l, r| {
        if (@abs(l - r) > 1e-6) single_found_spread = true;
        mono_energy += @abs((l + r) * 0.5);
    }
    try std.testing.expect(!single_found_spread);
    try std.testing.expect(mono_energy > 0.001);

    // Two oscillators, their pans at 0: as mono as one. They were put at
    // +0.7 and -0.7 unseen while the knobs read the middle (#122).
    for ([_]f64{ 0.0, 0.7 }) |pan| {
        const eng2 = try create_test_engine();
        defer destroy_test_engine(eng2);
        eng2.param_state.set_param(.osc2_engine, 2.0); // square
        eng2.param_state.set_param(.osc2_level, 1.0);
        eng2.param_state.set_param(.osc2_pan, pan);
        var multi_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
        var multi_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
        eng2.process(&multi_l, &multi_r, BLOCK_SIZE);
        eng2.handle_midi_event(&[_]u8{ 0x90, 69, 100 });
        eng2.process(&multi_l, &multi_r, BLOCK_SIZE);

        var multi_found_spread = false;
        for (multi_l, multi_r) |l, r| {
            if (@abs(l - r) > 1e-6) {
                multi_found_spread = true;
                break;
            }
        }
        // Wide only where the knob puts oscillator 2 to a side.
        try std.testing.expectEqual(pan != 0.0, multi_found_spread);
    }
}

fn peak_of(samples: []const f32) f32 {
    var peak: f32 = 0.0;
    for (samples) |x| peak = @max(peak, @abs(x));
    return peak;
}

fn db_of(ratio: f64) f64 {
    return 20.0 * @log10(@max(ratio, 1e-12));
}

const LEVEL_TEST_LEN = 64 * BLOCK_SIZE;

test "level: a voice at full velocity is 12 dB below full scale" {
    // It was 3 dB below: two oscillators, a resonance or a chord ran into the output stage.
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
    const left = try std.testing.allocator.alloc(f32, LEVEL_TEST_LEN);
    defer std.testing.allocator.free(left);
    const right = try std.testing.allocator.alloc(f32, LEVEL_TEST_LEN);
    defer std.testing.allocator.free(right);
    render_bus(eng, left, right);
    render_bus(eng, left, right);
    const sine_l = sine_level(left, 440.0);
    const sine_r = sine_level(right, 440.0);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), sine_l, 0.0015);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), sine_r, 0.0015);

    // Half the velocity is half the level.
    eng.handle_midi_event(&[_]u8{ 0x80, 69, 0 });
    render_bus(eng, left, right);
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 64 });
    render_bus(eng, left, right);
    render_bus(eng, left, right);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25 * 64.0 / 127.0), sine_level(left, 440.0), 0.001);

    // A saw: the same room, but for the overshoot of its band-limited edge.
    const saw = try create_test_engine();
    defer destroy_test_engine(saw);
    saw.param_state.set_param(.osc1_engine, 1.0);
    saw.param_state.set_param(.filter_bypass, 1.0);
    saw.param_state.set_param(.env_attack, 0.001);
    saw.param_state.set_param(.env_sustain, 1.0);
    saw.handle_midi_event(&[_]u8{ 0x90, 57, 127 });
    render_bus(saw, left, right);
    render_bus(saw, left, right);
    const saw_peak = peak_of(left);
    std.debug.print("\n[WP-444] one voice at full velocity: a sine {d:.4} ({d:.2} dBFS), a saw peaks at {d:.4} ({d:.2} dBFS)\n", .{ sine_l, db_of(sine_l), saw_peak, db_of(saw_peak) });
    try std.testing.expect(saw_peak > 0.22 and saw_peak < 0.31);
}

test "level: the mixer holds a voice at the power of one oscillator, and below that its levels are plain gains" {
    try std.testing.expectEqual(@as(f32, 1.0), mixer_gain(.{ 1.0, 0.0, 0.0, 0.0 }));
    try std.testing.expectEqual(@as(f32, 1.0), mixer_gain(.{ 0.5, 0.5, 0.5, 0.5 }));
    try std.testing.expectEqual(@as(f32, 1.0), mixer_gain(.{ 0.0, 0.0, 0.0, 0.0 }));
    try std.testing.expectApproxEqAbs(@as(f32, 0.70710678), mixer_gain(.{ 1.0, 1.0, 0.0, 0.0 }), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), mixer_gain(.{ 1.0, 1.0, 1.0, 1.0 }), 1e-6);
    // Out of range and not a number: held within what a level is.
    try std.testing.expectApproxEqAbs(@as(f32, 0.70710678), mixer_gain(.{ 7.0, 1.0, -3.0, std.math.nan(f32) }), 1e-6);
    // No step anywhere: a level that comes up from nothing, or crosses the point where the mix is full.
    var before = mixer_gain(.{ 1.0, 0.0, 0.3, 0.0 });
    var level: f32 = 0.0;
    while (level <= 1.0) : (level += 0.001) {
        const now = mixer_gain(.{ 1.0, level, 0.3, 0.0 });
        try std.testing.expect(@abs(now - before) < 0.001);
        try std.testing.expect(now <= before);
        before = now;
    }

    const len = 1024 * BLOCK_SIZE; // 3 s: the oscillators beat against each other
    const left = try std.testing.allocator.alloc(f32, len);
    defer std.testing.allocator.free(left);
    const right = try std.testing.allocator.alloc(f32, len);
    defer std.testing.allocator.free(right);
    var levels: [4]f64 = undefined;
    var peaks: [4]f32 = undefined;
    // One saw; two; three; three and the sub. Detuned by 7 cents, as one plays them.
    for (0..4) |more| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.filter_bypass, 1.0);
        eng.param_state.set_param(.env_attack, 0.001);
        eng.param_state.set_param(.env_sustain, 1.0);
        eng.param_state.set_param(.osc1_engine, 1.0);
        eng.param_state.set_param(.osc2_engine, 1.0);
        eng.param_state.set_param(.osc3_engine, 1.0);
        eng.param_state.set_param(.osc2_detune, 7.0);
        eng.param_state.set_param(.osc3_detune, -7.0);
        // The pans in the middle, so that left alone is the whole voice.
        eng.param_state.set_param(.osc2_pan, 0.002);
        eng.param_state.set_param(.osc3_pan, -0.002);
        eng.param_state.set_param(.osc2_level, if (more >= 1) 1.0 else 0.0);
        eng.param_state.set_param(.osc3_level, if (more >= 2) 1.0 else 0.0);
        eng.param_state.set_param(.sub_level, if (more >= 3) 1.0 else 0.0);
        eng.handle_midi_event(&[_]u8{ 0x90, 57, 127 });
        render_bus(eng, left[0..LEVEL_TEST_LEN], right[0..LEVEL_TEST_LEN]);
        render_bus(eng, left, right);
        levels[more] = @sqrt(rms_of(left) * rms_of(left) + rms_of(right) * rms_of(right));
        peaks[more] = @max(peak_of(left), peak_of(right));
    }
    std.debug.print("\n[WP-444] a voice of saws against one saw: two {d:.2} dB, three {d:.2} dB, three and the sub {d:.2} dB; peaks {d:.3}, {d:.3}, {d:.3}, {d:.3}\n", .{ db_of(levels[1] / levels[0]), db_of(levels[2] / levels[0]), db_of(levels[3] / levels[0]), peaks[0], peaks[1], peaks[2], peaks[3] });
    for (levels[1..]) |fuller| try std.testing.expect(@abs(db_of(fuller / levels[0])) < 0.8);
    // Even with every oscillator on its peak together, a voice stays 6 dB below full scale.
    for (peaks) |peak| try std.testing.expect(peak < 0.5);

    // A level that comes up from nothing does not move the voice (it dropped it by 1.5 dB).
    var quiet: [2]f64 = undefined;
    for ([_]f64{ 0.0, 0.002 }, 0..) |second, i| {
        const eng = try sine_test_engine(0);
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc2_level, second);
        eng.param_state.set_param(.osc2_octave, 1.0);
        eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
        render_bus(eng, left[0..LEVEL_TEST_LEN], right[0..LEVEL_TEST_LEN]);
        render_bus(eng, left[0..LEVEL_TEST_LEN], right[0..LEVEL_TEST_LEN]);
        quiet[i] = sine_level(left[0..LEVEL_TEST_LEN], 440.0);
    }
    try std.testing.expect(@abs(db_of(quiet[1] / quiet[0])) < 0.01);
}

test "level: a held note keeps its level when other notes join, and voices add up" {
    // Every voice was turned down by the number of voices: by 4.2 dB with
    // two, 8.3 dB with four, 11.5 dB with eight.
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
    const left = try std.testing.allocator.alloc(f32, LEVEL_TEST_LEN);
    defer std.testing.allocator.free(left);
    const right = try std.testing.allocator.alloc(f32, LEVEL_TEST_LEN);
    defer std.testing.allocator.free(right);
    render_bus(eng, left, right);
    render_bus(eng, left, right);
    const alone = sine_level(left, 440.0);
    const alone_rms = rms_of(left);
    for ([_]u8{ 60, 62, 64, 65, 67, 71, 72 }) |note| eng.handle_midi_event(&[_]u8{ 0x90, note, 127 });
    render_bus(eng, left, right);
    render_bus(eng, left, right);
    const among = sine_level(left, 440.0);
    const all_rms = rms_of(left);
    std.debug.print("\n[WP-444] a held note when seven more join: {d:.3} dB; eight voices against one: {d:.2} dB (10 log 8 = 9.03)\n", .{ db_of(among / alone), db_of(all_rms / alone_rms) });
    try std.testing.expect(@abs(db_of(among / alone)) < 0.05);
    try std.testing.expectApproxEqAbs(@as(f64, 9.03), db_of(all_rms / alone_rms), 0.3);
}

test "level: the matrix moves the whole voice by its whole amount, and leaves nothing at the block rate" {
    // The target "Level" moved oscillator 1 alone, before the filter, by
    // four fifths of its amount, once a block.
    const left = try std.testing.allocator.alloc(f32, LEVEL_TEST_LEN);
    defer std.testing.allocator.free(left);
    const right = try std.testing.allocator.alloc(f32, LEVEL_TEST_LEN);
    defer std.testing.allocator.free(right);
    const slot0 = param.MOD_MATRIX_BASE;
    // Two oscillators an octave apart, Macro 1 on the level.
    var seen: [4][2]f64 = undefined;
    for ([_][2]f64{ .{ 0.0, 0.0 }, .{ -0.5, 1.0 }, .{ -1.0, 1.0 }, .{ 1.0, 1.0 } }, 0..) |setting, i| {
        const eng = try sine_test_engine(0);
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_level, 0.7);
        eng.param_state.set_param(.osc2_level, 0.7);
        eng.param_state.set_param(.osc2_octave, 1.0);
        eng.param_state.set_param(.osc2_pan, 0.002);
        eng.param_state.set_param(@enumFromInt(slot0), 6.0);
        eng.param_state.set_param(@enumFromInt(slot0 + 1), 3.0);
        eng.param_state.set_param(@enumFromInt(slot0 + 2), setting[0]);
        eng.param_state.set_param(.macro_1, setting[1]);
        eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
        render_bus(eng, left, right);
        render_bus(eng, left, right);
        seen[i] = .{ sine_level(left, 440.0), sine_level(left, 880.0) };
    }
    std.debug.print("\n[WP-444] Macro 1 on the level, two oscillators: at rest {d:.4} and {d:.4}; amount -0.5: {d:.4} and {d:.4}; -1: {d:.5} and {d:.5}; +1: {d:.4} and {d:.4}\n", .{ seen[0][0], seen[0][1], seen[1][0], seen[1][1], seen[2][0], seen[2][1], seen[3][0], seen[3][1] });
    inline for (0..2) |osc| {
        try std.testing.expectApproxEqAbs(@as(f64, 0.25 * 0.7), seen[0][osc], 0.002);
        try std.testing.expectApproxEqRel(@as(f64, 0.5), seen[1][osc] / seen[0][osc], 0.01);
        try std.testing.expect(seen[2][osc] < 1e-4);
        try std.testing.expectApproxEqRel(@as(f64, 2.0), seen[3][osc] / seen[0][osc], 0.01);
    }

    // A tremolo: LFO 1 at 6 Hz on the level of a sine at 2093 Hz.
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.lfo_rate, 6.0);
    eng.param_state.set_param(.lfo_depth, 1.0);
    eng.param_state.set_param(@enumFromInt(slot0), 0.0);
    eng.param_state.set_param(@enumFromInt(slot0 + 1), 3.0);
    eng.param_state.set_param(@enumFromInt(slot0 + 2), 0.5);
    eng.handle_midi_event(&[_]u8{ 0x90, 96, 127 });
    render_bus(eng, left, right);
    render_bus(eng, left, right);
    const beside = try block_rate_sidebands_db(left, 44100.0, 2093.0, 44100.0 / @as(f64, BLOCK_SIZE));
    // The tremolo is there: the level swings by half its height each way.
    var lowest: f64 = 1.0;
    var highest: f64 = 0.0;
    var at: usize = 0;
    while (at + 256 <= left.len) : (at += 256) {
        const piece = rms_of(left[at..][0..256]) * std.math.sqrt2;
        lowest = @min(lowest, piece);
        highest = @max(highest, piece);
    }
    std.debug.print("[WP-444] a tremolo from the matrix: level {d:.3} to {d:.3}, {d:.1} dB beside the tone at the block rate\n", .{ lowest, highest, beside });
    try std.testing.expect(lowest < 0.25 * 0.56 and highest > 0.25 * 1.44);
    // A straight line from block to block for a level that swings by half its
    // height six times a second: what is left is the bend of the swing within
    // a block. (Set once a block it was a staircase.)
    try std.testing.expect(beside < -70.0);
}

test "level: the matrix moves the place of the whole voice, and nothing of it is lost on the way" {
    // The target "Pan" moved oscillator 1 alone, once a block.
    const left = try std.testing.allocator.alloc(f32, LEVEL_TEST_LEN);
    defer std.testing.allocator.free(left);
    const right = try std.testing.allocator.alloc(f32, LEVEL_TEST_LEN);
    defer std.testing.allocator.free(right);
    const slot0 = param.MOD_MATRIX_BASE;
    const one = 0.25 * std.math.sqrt2; // a voice all on one side

    // A voice in the middle: from side to side at equal power.
    var seen: [4][2]f64 = undefined;
    for ([_]f64{ 0.0, 0.5, 1.0, -1.0 }, 0..) |macro, i| {
        const eng = try sine_test_engine(0);
        defer destroy_test_engine(eng);
        eng.param_state.set_param(@enumFromInt(slot0), 6.0);
        eng.param_state.set_param(@enumFromInt(slot0 + 1), 4.0);
        eng.param_state.set_param(@enumFromInt(slot0 + 2), if (macro < 0.0) -1.0 else 1.0);
        eng.param_state.set_param(.macro_1, @abs(macro));
        eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
        render_bus(eng, left, right);
        render_bus(eng, left, right);
        seen[i] = .{ sine_level(left, 440.0), sine_level(right, 440.0) };
    }
    std.debug.print("\n[WP-444] Macro 1 on the place of a voice in the middle: {d:.4} / {d:.4}, half way right {d:.4} / {d:.4}, right {d:.5} / {d:.4}, left {d:.4} / {d:.5}\n", .{ seen[0][0], seen[0][1], seen[1][0], seen[1][1], seen[2][0], seen[2][1], seen[3][0], seen[3][1] });
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), seen[0][0], 0.0015);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), seen[0][1], 0.0015);
    try std.testing.expect(seen[1][1] > seen[1][0]);
    try std.testing.expect(seen[2][0] < 1e-4);
    try std.testing.expectApproxEqAbs(one, seen[2][1], 0.002);
    try std.testing.expect(seen[3][1] < 1e-4);
    const power = seen[0][0] * seen[0][0] + seen[0][1] * seen[0][1];
    for (seen) |place| try std.testing.expect(@abs(db_of((place[0] * place[0] + place[1] * place[1]) / power)) < 0.1);

    // An oscillator that stands all to the left, moved by the way from the
    // middle to the right: it stands in the middle. Moved further left, it
    // stays where it is. (As a balance of the finished voice, moving it to
    // the right made it silent, and moving it to the left 3 dB louder.)
    var placed: [3][2]f64 = undefined;
    for ([_]f64{ 0.0, 1.0, -1.0 }, 0..) |amount, i| {
        const eng = try sine_test_engine(0);
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_pan, -1.0);
        eng.param_state.set_param(@enumFromInt(slot0), 6.0);
        eng.param_state.set_param(@enumFromInt(slot0 + 1), 4.0);
        eng.param_state.set_param(@enumFromInt(slot0 + 2), amount);
        eng.param_state.set_param(.macro_1, 1.0);
        eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
        render_bus(eng, left, right);
        render_bus(eng, left, right);
        placed[i] = .{ sine_level(left, 440.0), sine_level(right, 440.0) };
    }
    std.debug.print("[WP-444] an oscillator on the left: {d:.4} / {d:.5}; moved right by one: {d:.4} / {d:.4}; moved left by one: {d:.4} / {d:.5}\n", .{ placed[0][0], placed[0][1], placed[1][0], placed[1][1], placed[2][0], placed[2][1] });
    try std.testing.expectApproxEqAbs(one, placed[0][0], 0.002);
    try std.testing.expect(placed[0][1] < 1e-4);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), placed[1][0], 0.002);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), placed[1][1], 0.002);
    try std.testing.expectApproxEqAbs(one, placed[2][0], 0.002);
    try std.testing.expect(placed[2][1] < 1e-4);

    // A voice with a left and a right of its own: oscillator 1 on the left
    // (440 Hz), oscillator 2 on the right (880 Hz). Moved all the way right,
    // both are on the right at the level they had; half way, the left one
    // stands in the middle.
    var wide: [3][4]f64 = undefined;
    for ([_]f64{ 0.0, 0.5, 1.0 }, 0..) |macro, i| {
        const eng = try sine_test_engine(0);
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_level, 0.7);
        eng.param_state.set_param(.osc1_pan, -1.0);
        eng.param_state.set_param(.osc2_level, 0.7);
        eng.param_state.set_param(.osc2_octave, 1.0);
        eng.param_state.set_param(.osc2_pan, 1.0);
        eng.param_state.set_param(@enumFromInt(slot0), 6.0);
        eng.param_state.set_param(@enumFromInt(slot0 + 1), 4.0);
        eng.param_state.set_param(@enumFromInt(slot0 + 2), 1.0);
        eng.param_state.set_param(.macro_1, macro);
        eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
        render_bus(eng, left, right);
        render_bus(eng, left, right);
        wide[i] = .{ sine_level(left, 440.0), sine_level(right, 440.0), sine_level(left, 880.0), sine_level(right, 880.0) };
    }
    const each = one * 0.7;
    std.debug.print("[WP-444] two oscillators, left and right: 440 Hz {d:.4} / {d:.5}, 880 Hz {d:.5} / {d:.4}; half way right: 440 Hz {d:.4} / {d:.4}; all the way: 440 Hz {d:.5} / {d:.4}, 880 Hz {d:.5} / {d:.4}\n", .{ wide[0][0], wide[0][1], wide[0][2], wide[0][3], wide[1][0], wide[1][1], wide[2][0], wide[2][1], wide[2][2], wide[2][3] });
    try std.testing.expectApproxEqAbs(each, wide[0][0], 0.003);
    try std.testing.expect(wide[0][1] < 1e-3);
    try std.testing.expect(wide[0][2] < 1e-3);
    try std.testing.expectApproxEqAbs(each, wide[0][3], 0.003);
    // Half way: the left oscillator in the middle at equal power, the right one where it was.
    try std.testing.expectApproxEqAbs(each * 0.70710678, wide[1][0], 0.003);
    try std.testing.expectApproxEqAbs(each * 0.70710678, wide[1][1], 0.003);
    try std.testing.expectApproxEqAbs(each, wide[1][3], 0.003);
    // All the way: nothing on the left, both on the right as loud as they were.
    try std.testing.expect(wide[2][0] < 1e-3 and wide[2][2] < 1e-3);
    try std.testing.expectApproxEqAbs(each, wide[2][1], 0.003);
    try std.testing.expectApproxEqAbs(each, wide[2][3], 0.003);

    // A voice that is moved by LFO 1 at 6 Hz: one in the middle from side
    // to side (one place), and a wide one from where it stands to the right
    // and back (two channels). The wide one is not carried through the
    // middle here: there the channel that comes over changes (the left one
    // on the way right, the right one on the way left), and the level of a
    // channel has a corner. That corner belongs to the law, whatever the
    // step of time, and is 60 dB beside the tone when crossed 12 times a second.
    for ([_]bool{ false, true }) |two| {
        const eng = try sine_test_engine(0);
        defer destroy_test_engine(eng);
        if (two) {
            eng.param_state.set_param(.osc1_level, 0.7);
            eng.param_state.set_param(.osc2_level, 0.7);
            eng.param_state.set_param(.osc2_pan, 1.0);
            eng.param_state.set_param(.osc1_pan, -1.0);
            eng.param_state.set_param(.lfo_polarity, 1.0);
        }
        eng.param_state.set_param(.lfo_rate, 6.0);
        eng.param_state.set_param(.lfo_depth, 1.0);
        eng.param_state.set_param(@enumFromInt(slot0), 0.0);
        eng.param_state.set_param(@enumFromInt(slot0 + 1), 4.0);
        eng.param_state.set_param(@enumFromInt(slot0 + 2), 0.7);
        eng.handle_midi_event(&[_]u8{ 0x90, 96, 127 });
        render_bus(eng, left, right);
        render_bus(eng, left, right);
        const beside = try block_rate_sidebands_db(right, 44100.0, 2093.0, 44100.0 / @as(f64, BLOCK_SIZE));
        std.debug.print("[WP-444] a voice moved from side to side by the matrix ({s}): {d:.1} dB beside the tone at the block rate\n", .{ if (two) "two channels" else "one place", beside });
        try std.testing.expect(beside < -70.0);
    }
}

test "level: the master volume takes the room back, up to 12 dB" {
    const left = try std.testing.allocator.alloc(f32, LEVEL_TEST_LEN);
    defer std.testing.allocator.free(left);
    const right = try std.testing.allocator.alloc(f32, LEVEL_TEST_LEN);
    defer std.testing.allocator.free(right);
    for ([_][2]f64{ .{ 0.5, 0.125 }, .{ 1.0, 0.25 }, .{ 4.0, 1.0 }, .{ 9.0, 1.0 } }) |setting| {
        const eng = try sine_test_engine(0);
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.master_volume, setting[0]);
        eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
        render_bus(eng, left, right);
        render_bus(eng, left, right);
        try std.testing.expectApproxEqRel(setting[1], sine_level(left, 440.0), 0.01);
    }
}

test "level: the master volume is the last gain: it changes neither the distortion nor what the follower hears, and a tail follows it" {
    // The volume stood in front of the FX chain: turned down, it took the
    // distortion away, and a tail of the reverb did not follow it.
    const left = try std.testing.allocator.alloc(f32, LEVEL_TEST_LEN);
    defer std.testing.allocator.free(left);
    const right = try std.testing.allocator.alloc(f32, LEVEL_TEST_LEN);
    defer std.testing.allocator.free(right);
    const quiet_left = try std.testing.allocator.alloc(f32, LEVEL_TEST_LEN);
    defer std.testing.allocator.free(quiet_left);

    // A sine through the distortion, the volume at 1 and at a quarter: the same wave, a quarter as large.
    var third: [2]f64 = undefined;
    var first: [2]f64 = undefined;
    var followed: [2]f32 = undefined;
    for ([_]f64{ 1.0, 0.25 }, 0..) |volume, i| {
        const eng = try sine_test_engine(0);
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.master_volume, volume);
        eng.param_state.set_param(.fx_distortion_mix, 1.0);
        eng.param_state.set_param(.fx_distortion_drive, 0.7);
        // The follower in use: slot 1 sends it to the resonance, where a sine without a filter does not hear it.
        const slot1 = param.MOD_MATRIX_BASE + param.MOD_MATRIX_SLOT_STRIDE;
        eng.param_state.set_param(@enumFromInt(slot1), 3.0);
        eng.param_state.set_param(@enumFromInt(slot1 + 1), 1.0);
        eng.param_state.set_param(@enumFromInt(slot1 + 2), 0.3);
        eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
        const out = if (i == 0) left else quiet_left;
        render_bus(eng, out, right);
        render_bus(eng, out, right);
        first[i] = sine_level(out, 440.0);
        third[i] = sine_level(out, 1320.0);
        followed[i] = eng.part_at(0).env_follow_value;
    }
    std.debug.print("\n[WP-444] a sine through the distortion: fundamental {d:.4}, third partial {d:.4} at volume 1; {d:.4} and {d:.4} at a quarter; the follower hears {d:.4} and {d:.4}\n", .{ first[0], third[0], first[1], third[1], followed[0], followed[1] });
    try std.testing.expect(third[0] > 0.002); // it distorts
    try std.testing.expectApproxEqRel(@as(f64, 0.25), first[1] / first[0], 0.002);
    try std.testing.expectApproxEqRel(@as(f64, 0.25), third[1] / third[0], 0.002);
    // The follower is in front of the volume, and it is heard with separate outputs too (render_bus is process_multi).
    try std.testing.expect(followed[0] > 0.3);
    try std.testing.expectApproxEqRel(followed[0], followed[1], 0.001);

    // Inside the FX chain a voice at full velocity stands where it stood: the
    // follower, which hears the chain's level, reads what it reads from a
    // sine of 0.7071 (the old level of a voice in the middle).
    var reference = env_follow_mod.EnvFollower.init(10.0, 100.0, 44100.0);
    var last: f32 = 0.0;
    {
        var block_in: [BLOCK_SIZE]f32 = undefined;
        var block_out: [BLOCK_SIZE]f32 = undefined;
        var n: usize = 0;
        for (0..2 * 64) |_| {
            for (&block_in) |*x| {
                x.* = 0.70710678 * @sin(2.0 * std.math.pi * 440.0 * @as(f32, @floatFromInt(n)) / 44100.0);
                n += 1;
            }
            reference.process_block(&block_in, &block_out);
            last = block_out[BLOCK_SIZE - 1];
        }
    }
    const clean = try sine_test_engine(0);
    defer destroy_test_engine(clean);
    const slot1 = param.MOD_MATRIX_BASE + param.MOD_MATRIX_SLOT_STRIDE;
    clean.param_state.set_param(@enumFromInt(slot1), 3.0);
    clean.param_state.set_param(@enumFromInt(slot1 + 1), 1.0);
    clean.param_state.set_param(@enumFromInt(slot1 + 2), 0.3);
    clean.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
    render_bus(clean, left, right);
    render_bus(clean, left, right);
    try std.testing.expectApproxEqRel(last, clean.part_at(0).env_follow_value, 0.05);

    // A tail of the reverb follows the volume after the note has ended and
    // its voice is gone: nothing comes into the FX chain any more.
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.env_release, 0.001);
    eng.param_state.set_param(.fx_reverb_mix, 0.6);
    eng.param_state.set_param(.fx_reverb_decay, 0.9);
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
    render_bus(eng, left, right);
    eng.handle_midi_event(&[_]u8{ 0x80, 69, 0 });
    render_bus(eng, left[0 .. 16 * BLOCK_SIZE], right[0 .. 16 * BLOCK_SIZE]);
    try std.testing.expectEqual(@as(u32, 0), eng.voice_manager.active_count());
    render_bus(eng, left[0 .. 16 * BLOCK_SIZE], right[0 .. 16 * BLOCK_SIZE]);
    const tail = rms_of(left[0 .. 16 * BLOCK_SIZE]);
    eng.param_state.set_param(.master_volume, 0.0);
    render_bus(eng, left[0 .. 16 * BLOCK_SIZE], right[0 .. 16 * BLOCK_SIZE]);
    render_bus(eng, left[0 .. 16 * BLOCK_SIZE], right[0 .. 16 * BLOCK_SIZE]);
    const silenced = rms_of(left[0 .. 16 * BLOCK_SIZE]);
    std.debug.print("[WP-444] the tail of the reverb: {d:.5}, with the volume turned to nothing {d:.7}\n", .{ tail, silenced });
    try std.testing.expect(tail > 1e-4);
    try std.testing.expect(silenced < tail * 1e-3);
}

test "voices: a voice that nothing moves sounds the same through the short loops and through the ones with ramps" {
    // One oscillator (one place), unison, and two oscillators (both a left and
    // a right of their own: a voice of several oscillators places them apart).
    const Kind = struct { unison: f64, second: f64 };
    for ([_]Kind{ .{ .unison = 1.0, .second = 0.0 }, .{ .unison = 5.0, .second = 0.0 }, .{ .unison = 1.0, .second = 1.0 } }) |kind| {
        const unison_voices = kind.unison;
        var renders: [2][]f32 = undefined;
        var rights: [2][]f32 = undefined;
        for (&renders) |*render| render.* = try std.testing.allocator.alloc(f32, LEVEL_TEST_LEN);
        defer for (renders) |render| std.testing.allocator.free(render);
        for (&rights) |*render| render.* = try std.testing.allocator.alloc(f32, LEVEL_TEST_LEN);
        defer for (rights) |render| std.testing.allocator.free(render);
        for (renders, rights, 0..) |left, right, which| {
            const eng = try create_test_engine();
            defer destroy_test_engine(eng);
            eng.param_state.set_param(.osc1_engine, 1.0);
            eng.param_state.set_param(.osc1_uni_count, unison_voices);
            eng.param_state.set_param(.osc1_uni_detune, 0.3);
            eng.param_state.set_param(.osc1_uni_spread, 0.8);
            eng.param_state.set_param(.osc2_engine, 1.0);
            eng.param_state.set_param(.osc2_level, kind.second);
            eng.force_voice_ramps = which == 1;
            eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
            eng.handle_midi_event(&[_]u8{ 0x90, 64, 80 });
            render_bus(eng, left, right);
        }
        try std.testing.expect(peak_of(renders[0]) > 0.05);
        try std.testing.expectEqualSlices(f32, renders[0], renders[1]);
        try std.testing.expectEqualSlices(f32, rights[0], rights[1]);
    }
}

test "voices: a key struck again while its note rings out fades the old note, it does not cut it" {
    // The old voice was switched off from one sample to the next: a click
    // on every repeated note that had a release. How large the step of a
    // cut is depends on where in its wave the old note stands; the key is
    // struck again at four moments, a block apart (0.28 of a period at 440
    // Hz each), so that a cut would show at one of them at least.
    const left = try std.testing.allocator.alloc(f32, LEVEL_TEST_LEN);
    defer std.testing.allocator.free(left);
    const right = try std.testing.allocator.alloc(f32, LEVEL_TEST_LEN);
    defer std.testing.allocator.free(right);
    var worst: f32 = 0.0;
    var steady: f32 = 0.0;
    var ringing: f64 = 0.0;
    for ([_]usize{ 16, 17, 18, 19 }) |blocks| {
        const eng = try sine_test_engine(0);
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.env_release, 0.5);
        eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
        render_bus(eng, left, right);
        render_bus(eng, left, right);
        steady = steepest_step(left);
        // Let go, and struck again 46 to 55 ms into the release: the old
        // note still has more than half its level. One recording, so that
        // the moment of the second stroke (the joint of two blocks) is in it.
        const joint = blocks * BLOCK_SIZE;
        eng.handle_midi_event(&[_]u8{ 0x80, 69, 0 });
        render_bus(eng, left[0..joint], right[0..joint]);
        ringing = rms_of(left[joint - BLOCK_SIZE .. joint]) * std.math.sqrt2;
        try std.testing.expect(ringing > 0.5 * 0.25);
        eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
        render_bus(eng, left[joint..], right[joint..]);
        worst = @max(worst, steepest_step(left[joint - BLOCK_SIZE ..]));
        // The old voice is gone: one note of the key sounds.
        try std.testing.expectEqual(@as(u32, 1), eng.voice_manager.active_count());
    }
    std.debug.print("\n[WP-507] a key struck again 46 to 55 ms into its release (the old note at about {d:.3}), at four places of its wave: the steepest step from sample to sample is {d:.4}, of the steady note {d:.4}\n", .{ ringing, worst, steady });
    // The old note going and the new one coming overlap for 4 ms: at most
    // the steps of two notes. A cut steps by what the old note is at that
    // moment: up to its level, ten times the step of the steady note.
    try std.testing.expect(worst < 2.5 * steady);
}

/// The sound of layer A in layers B to D as well, their switches left as
/// they are: a test that fills the pool hears every voice alike.
fn sound_of_a_in_every_layer(eng: *Engine) void {
    const a = eng.param_state.read_snapshot();
    for (1..PART_COUNT) |layer| {
        for (0..param.PARAM_COUNT) |id| {
            if (param.is_shared(id) or id == @intFromEnum(param.ParamID.layer_on)) continue;
            eng.layer_state(layer).set_param(@enumFromInt(id), a.values[id]);
        }
    }
}

/// The note `index` of a pool filled one note after the other: keys 0 to
/// 127 of layer A from MIDI, then the same keys in layer B, C and D, as the
/// engine strikes a layer's notes. A pool of more voices than there are
/// keys fills that way (WP-499); B to D stay switched off, so that a key
/// struck later is layer A's alone.
fn strike_note(eng: *Engine, index: usize, velocity: u7) void {
    const key: u7 = @intCast(index % 128);
    const layer = index / 128;
    if (layer == 0) {
        eng.handle_midi_event(&[_]u8{ 0x90, key, velocity });
    } else {
        eng.part_note(eng.part_at(layer), true, key, velocity, -1);
    }
}

fn voice_of(eng: *Engine, note: u8, layer: u8) ?usize {
    for (&eng.voice_pool.hot, &eng.voice_pool.cold, 0..) |*hot, *cold, ci| {
        for (0..voice.CHUNK_SIZE) |si| {
            if (hot.active[si] and cold.note[si] == note and cold.layer[si] == layer and hot.env_stage[si] != .choke) return ci * voice.CHUNK_SIZE + si;
        }
    }
    return null;
}

fn stage_of(eng: *Engine, note: u8) ?voice.EnvStage {
    const v = voice_of(eng, note, 0) orelse return null;
    return eng.voice_pool.hot[v / voice.CHUNK_SIZE].env_stage[v % voice.CHUNK_SIZE];
}

test "plugin: no NaN or infinity leaves the engine on any bus, and it is reported (#526)" {
    // The main bus and an aux bus each get a NaN after the block, as a
    // fault of the engine would leave one.
    for ([_]usize{ 0, 5 }) |bus| {
        const eng = try sine_test_engine(0);
        defer destroy_test_engine(eng);
        var queue: error_queue_mod.ErrorQueue = .{};
        eng.error_queue = &queue;
        var buses: OutputBuses = .{};
        eng.handle_midi_event(&[_]u8{ 0x90, 69, 100 });
        for (0..4) |_| eng.process_multi(&buses, BLOCK_SIZE);
        eng.test_nan_into_bus = bus;
        var reported: u32 = 0;
        for (0..8) |_| {
            eng.process_multi(&buses, BLOCK_SIZE);
            for (buses.buses) |each| {
                for (each) |channel| {
                    for (channel) |x| try std.testing.expect(std.math.isFinite(x));
                }
            }
            while (queue.pop()) |entry| {
                if (entry.code == .nan_detected) reported += entry.detail;
            }
        }
        try std.testing.expectEqual(@as(u32, 8), reported);
    }
}

test "sustain pedal: a key let go with the pedal down sounds on until the pedal comes up (#533)" {
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.env_release, 0.5);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    eng.handle_midi_event(&[_]u8{ 0xB0, 64, 127 });
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    eng.handle_midi_event(&[_]u8{ 0x90, 64, 100 }); // held through the pedal
    for (0..4) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    eng.handle_midi_event(&[_]u8{ 0x80, 60, 0 });
    for (0..20) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expect(stage_of(eng, 60).? != .release);
    // Up: the key let go goes into its release, the held one does not.
    eng.handle_midi_event(&[_]u8{ 0xB0, 64, 0 });
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(voice.EnvStage.release, stage_of(eng, 60).?);
    try std.testing.expect(stage_of(eng, 64).? != .release);
}

test "sustain pedal: a key struck again while it is held by the pedal is held by its key (#533)" {
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    eng.handle_midi_event(&[_]u8{ 0xB0, 64, 100 });
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    eng.handle_midi_event(&[_]u8{ 0x80, 60, 0 });
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 90 });
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    eng.handle_midi_event(&[_]u8{ 0xB0, 64, 0 });
    for (0..4) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    // The key is down: its note sounds on after the pedal.
    try std.testing.expect(stage_of(eng, 60).? != .release);
    eng.handle_midi_event(&[_]u8{ 0x80, 60, 0 });
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(voice.EnvStage.release, stage_of(eng, 60).?);
}

test "reset all controllers: the wheels rest, the pressure is gone, the pedal lets go (#533)" {
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    eng.handle_midi_event(&[_]u8{ 0xE0, 0x7F, 0x7F });
    eng.handle_midi_event(&[_]u8{ 0xB0, 1, 100 });
    eng.handle_midi_event(&[_]u8{ 0xD0, 90 });
    eng.handle_midi_event(&[_]u8{ 0xB0, 64, 127 });
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    eng.handle_midi_event(&[_]u8{ 0x80, 60, 0 });
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    eng.handle_midi_event(&[_]u8{ 0xB0, 121, 0 });
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(f32, 0.0), eng.pitch_bend);
    try std.testing.expectEqual(@as(f32, 0.0), eng.mod_wheel);
    try std.testing.expectEqual(@as(f32, 0.0), eng.last_aftertouch);
    try std.testing.expect(!eng.sustain_down);
    try std.testing.expectEqual(voice.EnvStage.release, stage_of(eng, 60).?);
}

/// Two keys of the host through the chord memory, root, third and fifth: 48 on
/// channel 0 (48, 52, 55) and 55 on channel 5 (55, 59, 62), five notes.
fn two_chords() !*Engine {
    const eng = try create_test_engine();
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    eng.param_state.set_param(.env_sustain, 1.0);
    eng.param_state.set_param(.chord_on, 1.0);
    eng.param_state.set_param(.chord_interval_1, 4.0);
    eng.param_state.set_param(.chord_interval_2, 7.0);
    eng.process(&l, &r, BLOCK_SIZE);
    eng.key_from_host(true, 48, 100, 11, 0);
    eng.key_from_host(true, 55, 100, 12, 5);
    for (0..10) |_| eng.process(&l, &r, BLOCK_SIZE);
    return eng;
}

test "voices: a choke by channel leaves a note the chord of another channel still holds" {
    // The note both chords have is one voice and carries the channel of the
    // first: a choke of that channel ended it for both.
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for ([_][2]i32{ .{ -1, 0 }, .{ 11, -1 }, .{ 11, 0 } }) |name| {
        const eng = try two_chords();
        defer destroy_test_engine(eng);
        try std.testing.expectEqual(@as(u32, 5), eng.voice_manager.active_count());
        eng.choke_from_host(null, name[0], @intCast(name[1]));
        for (0..4) |_| eng.process(&l, &r, BLOCK_SIZE);
        for ([_]u8{ 48, 52 }) |note| try std.testing.expect(voice_of(eng, note, 0) == null);
        for ([_]u8{ 55, 59, 62 }) |note| try std.testing.expect(voice_of(eng, note, 0) != null);
        // And the other channel's ends with its own choke.
        eng.choke_from_host(null, -1, 5);
        for (0..4) |_| eng.process(&l, &r, BLOCK_SIZE);
        try std.testing.expectEqual(@as(u32, 0), eng.voice_manager.active_count());
    }
}

test "voices: a choke ends a chord the pedal holds" {
    // It was only noted for the pedal's way up, and sounded on.
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for ([_]bool{ false, true }) |let_go| {
        const eng = try two_chords();
        defer destroy_test_engine(eng);
        eng.handle_midi_event(&[_]u8{ 0xB0, 64, 127 });
        if (let_go) eng.key_from_host(false, 48, 0, 11, 0);
        for (0..4) |_| eng.process(&l, &r, BLOCK_SIZE);
        try std.testing.expectEqual(@as(u32, 5), eng.voice_manager.active_count());
        eng.choke_from_host(48, 11, 0);
        for (0..4) |_| eng.process(&l, &r, BLOCK_SIZE);
        for ([_]u8{ 48, 52 }) |note| try std.testing.expect(voice_of(eng, note, 0) == null);
        for ([_]u8{ 55, 59, 62 }) |note| try std.testing.expect(voice_of(eng, note, 0) != null);
        // The pedal still holds what is let go after it.
        eng.key_from_host(false, 55, 0, 12, 5);
        for (0..4) |_| eng.process(&l, &r, BLOCK_SIZE);
        try std.testing.expectEqual(@as(u32, 3), eng.voice_manager.active_count());
        eng.handle_midi_event(&[_]u8{ 0xB0, 64, 0 });
        for (eng.part_at(0).chord_asked) |asked| try std.testing.expectEqual(@as(u8, 0), asked);
    }
}

test "voices: a voice taken while its envelope is still in its attack starts the new note" {
    // A new note was known by its stage: `attack` on a voice whose envelope
    // was not in its attack. Taken while it still was, the voice went on
    // with the envelope of the note before.
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.env_attack, 0.5);
    // The note below is layer B's, and a voice of layer B has layer B's
    // envelope (WP-499).
    eng.layer_state(1).set_param(.env_attack, 0.5);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    sound_of_a_in_every_layer(eng);
    for (0..voice.MAX_VOICES) |i| strike_note(eng, i, 100);
    for (0..10) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    // The four oldest gave way while the pool filled up; the rest are 29 ms into their attack.
    try std.testing.expectEqual(@as(u32, voice.MAX_VOICES - vm.VOICE_RESERVE), eng.voice_manager.active_count());
    // Between two blocks: four notes take the four voices that are free
    // (each makes the oldest give way: marked, not fading yet), and a fifth
    // has to take one of those, the envelope of which is in its attack.
    for ([_]u8{ 0, 1, 2, 3 }) |key| eng.handle_midi_event(&[_]u8{ 0x90, key, 100 });
    eng.voice_manager.note_on(60, 127, 1, -1);
    const taken = voice_of(eng, 60, 1) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(voice.EnvStage.attack, eng.envelopes[taken].stage);
    try std.testing.expect(eng.envelopes[taken].value > 0.03); // of the note before
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    // The envelope began again: one block of an attack of half a second.
    try std.testing.expect(eng.envelopes[taken].value < 0.01);
    try std.testing.expectEqual(@as(f32, 0.0), eng.choke_pos[taken]);
    try std.testing.expectEqual(voice.EnvStage.attack, eng.voice_pool.hot[taken / voice.CHUNK_SIZE].env_stage[taken % voice.CHUNK_SIZE]);
}

test "voices: a note struck and let go between two blocks sounds for a block's length, and ends" {
    // Its release was asked for before its first block: the voice was
    // dropped without a sound (a ratchet of the arpeggiator with a short gate).
    for ([_]usize{ BLOCK_SIZE, 1 }) |first_frames| {
        // The first call of the engine is a whole block, or one sample (a
        // host cuts its blocks where its events are): the note lasts the same.
        const eng = try sine_test_engine(0);
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.env_release, 0.05);
        var buses: OutputBuses = .{};
        eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
        eng.handle_midi_event(&[_]u8{ 0x80, 69, 0 });
        const voice_idx = voice_of(eng, 69, 0) orelse return error.TestUnexpectedResult;
        var sounded: usize = 0;
        var peak: f32 = 0.0;
        var calls: usize = 0;
        while (calls < 8) : (calls += 1) {
            const frames = if (calls == 0) first_frames else BLOCK_SIZE - (sounded % BLOCK_SIZE);
            eng.process_multi(&buses, @intCast(frames));
            peak = @max(peak, peak_of(buses.buses[0][0][0..frames]));
            // The call in which the release began does not count as sounding in full.
            if (eng.envelopes[voice_idx].stage == .release or eng.envelopes[voice_idx].stage == .idle) break;
            sounded += frames;
        }
        // It was let go when a block's length had passed, and had reached its level (an attack of 1 ms).
        try std.testing.expectEqual(voice.EnvStage.release, eng.envelopes[voice_idx].stage);
        try std.testing.expectEqual(@as(usize, BLOCK_SIZE), sounded);
        try std.testing.expect(peak > 0.2);
        for (0..64) |_| eng.process_multi(&buses, BLOCK_SIZE);
        try std.testing.expectEqual(@as(u32, 0), eng.voice_manager.active_count());
    }
}

test "voices: a choked key is let go: in a mono layer the key under it takes the voice back, and the pedal holds neither" {
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.voice_mode, 1.0);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    // With an id and a channel, and with neither.
    for ([_][2]i32{ .{ 5, 0 }, .{ -1, -1 } }) |name| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        eng.key_from_host(true, 60, 100, if (name[0] < 0) -1 else 4, @intCast(name[1]));
        for (0..4) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
        eng.key_from_host(true, 64, 100, name[0], @intCast(name[1]));
        for (0..4) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
        eng.choke_from_host(64, name[0], @intCast(name[1]));
        for (0..8) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
        try std.testing.expectEqual(@as(u8, 0), eng.key_layers[64]);
        try std.testing.expect(voice_of(eng, 64, 0) == null);
        const back = voice_of(eng, 60, 0) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(voice.EnvStage.sustain, eng.envelopes[back].stage);
        // The pedal down: a choke ends the note all the same.
        eng.handle_midi_event(&[_]u8{ 0xB0, 64, 127 });
        eng.choke_from_host(60, -1, -1);
        for (0..8) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
        try std.testing.expectEqual(@as(u32, 0), eng.voice_manager.active_count());
        try std.testing.expectEqual(@as(u8, 0), eng.key_layers[60]);
        eng.handle_midi_event(&[_]u8{ 0xB0, 64, 0 });
    }
}

test "voices: a choke of the host ends the note it names, by key, by id, or both, and no other" {
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.env_release, 2.0);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    eng.key_from_host(true, 60, 100, 5, 0);
    eng.key_from_host(true, 64, 100, 6, 0);
    for (0..10) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    // The key with the id of another note: nothing ends, and nothing is
    // let go either. (The key was let go first, whatever the id: a note
    // the host had neither let go nor choked went into its release.)
    eng.choke_from_host(60, 99, -1);
    for (0..4) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(u32, 2), eng.voice_manager.active_count());
    const held = voice_of(eng, 60, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(voice.EnvStage.sustain, eng.envelopes[held].stage);
    // The id alone.
    eng.choke_from_host(null, 6, -1);
    for (0..4) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(u32, 1), eng.voice_manager.active_count());
    try std.testing.expect(voice_of(eng, 64, 0) == null);
    // The key and its id.
    eng.choke_from_host(60, 5, -1);
    for (0..4) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(u32, 0), eng.voice_manager.active_count());

    // With the chord memory a key is its chord, and the voices of the chord
    // carry no id: the id of the key ends all of them, and the chord memory
    // asks for none of them any more.
    eng.param_state.set_param(.chord_on, 1.0);
    eng.param_state.set_param(.chord_interval_1, 4.0);
    eng.param_state.set_param(.chord_interval_2, 7.0);
    eng.process(&out_l, &out_r, BLOCK_SIZE); // the switch is read
    eng.key_from_host(true, 48, 100, 7, 0);
    for (0..10) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    const chord_voices = eng.voice_manager.active_count();
    try std.testing.expect(chord_voices >= 3);
    eng.choke_from_host(null, 99, -1); // no note has this id
    for (0..4) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(chord_voices, eng.voice_manager.active_count());
    eng.choke_from_host(null, 7, -1);
    for (0..4) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(u32, 0), eng.voice_manager.active_count());
    try std.testing.expectEqual(@as(u8, 0), eng.part_at(0).chord_started_count[48]);
    for (eng.part_at(0).chord_asked) |asked| try std.testing.expectEqual(@as(u8, 0), asked);
    // Two chords that share a note (48 with 52 and 55; 55 with 59 and 62):
    // the choke of the second key leaves the note they share to the first.
    eng.key_from_host(true, 48, 100, 11, 0);
    eng.key_from_host(true, 55, 100, 12, 0);
    for (0..10) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(u32, 5), eng.voice_manager.active_count());
    // A key the host does not hold has no note to choke, whatever the id (52 sounds as part of a chord).
    eng.choke_from_host(52, 99, -1);
    for (0..4) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(u32, 5), eng.voice_manager.active_count());
    eng.choke_from_host(55, 12, -1);
    for (0..4) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(u32, 3), eng.voice_manager.active_count());
    const shared = voice_of(eng, 55, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(voice.EnvStage.sustain, eng.envelopes[shared].stage);
    // A note-off that names another note of the key lets nothing go
    // (a host may send it after the note-on of the next note of that key).
    eng.key_from_host(false, 48, 0, 77, 0);
    for (0..4) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(i32, 11), eng.key_note_id[48]);
    try std.testing.expectEqual(voice.EnvStage.sustain, eng.envelopes[shared].stage);
    eng.choke_from_host(null, 11, -1);
    for (0..4) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(u32, 0), eng.voice_manager.active_count());

    // Every note: the keys are forgotten, and no controller was moved for it.
    eng.key_from_host(true, 50, 100, 8, 0);
    for (0..4) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    const cc_before = eng.voice_manager.last_cc_seq.load(.acquire);
    eng.choke_from_host(null, -1, -1);
    for (0..4) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(u32, 0), eng.voice_manager.active_count());
    try std.testing.expectEqual(cc_before, eng.voice_manager.last_cc_seq.load(.acquire));
    for (eng.key_note_id) |id| try std.testing.expectEqual(@as(i32, -1), id);
    // "All notes off" by MIDI forgets the ids as well.
    eng.key_from_host(true, 50, 100, 9, 0);
    eng.handle_midi_event(&[_]u8{ 0xB0, 123, 0 });
    try std.testing.expectEqual(@as(i32, -1), eng.key_note_id[50]);
}

test "voices: when the pool is nearly full the oldest note fades out and makes room" {
    // No voice gave way until all 128 were taken, and then the oldest was
    // taken from one sample to the next.
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    const left = try std.testing.allocator.alloc(f32, LEVEL_TEST_LEN);
    defer std.testing.allocator.free(left);
    const right = try std.testing.allocator.alloc(f32, LEVEL_TEST_LEN);
    defer std.testing.allocator.free(right);
    // The oldest note loud, the others as quiet as a key can be struck.
    sound_of_a_in_every_layer(eng);
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });
    render_bus(eng, left[0 .. 8 * BLOCK_SIZE], right[0 .. 8 * BLOCK_SIZE]);
    var note: usize = 0;
    while (eng.voice_manager.active_count() < voice.MAX_VOICES - vm.VOICE_RESERVE) : (note += 1) {
        // Key 69 is the loud note's, in every layer: what is measured at 440 Hz is it alone.
        if (note % 128 == 69) continue;
        strike_note(eng, note, 1);
    }
    render_bus(eng, left[0 .. 8 * BLOCK_SIZE], right[0 .. 8 * BLOCK_SIZE]); // their attacks
    // One recording across the moment the next note comes.
    const joint = 32 * BLOCK_SIZE;
    render_bus(eng, left[0..joint], right[0..joint]);
    const steady = steepest_step(left[0..joint]);
    const loud = sine_level(left[0..joint], 440.0);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), loud, 0.01);
    // The loop ends on an index not struck yet: the next note, unless it is
    // the loud key's in another layer.
    const next = if (note % 128 == 69) note + 1 else note;
    strike_note(eng, next, 1);
    render_bus(eng, left[joint..], right[joint..]);
    const giving_way = steepest_step(left[joint - BLOCK_SIZE .. joint + 8 * BLOCK_SIZE]);
    const after = sine_level(left[joint + 8 * BLOCK_SIZE ..], 440.0);
    std.debug.print("[WP-507] the oldest of {d} notes gives way to the next: the steepest step from sample to sample is {d:.4} (before {d:.4}); 23 ms later {d:.5} of its {d:.4} are left\n", .{ voice.MAX_VOICES - vm.VOICE_RESERVE, giving_way, steady, after, loud });
    try std.testing.expect(giving_way < 1.3 * steady);
    try std.testing.expect(after < 0.02 * loud);
    try std.testing.expectEqual(@as(u32, voice.MAX_VOICES - vm.VOICE_RESERVE), eng.voice_manager.active_count());
}

test "voices: all sound off ends every note now, all notes off lets them ring out, and the arpeggiator lets go of its keys" {
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.env_release, 1.0);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for ([_]u8{ 60, 64, 67 }) |key| eng.handle_midi_event(&[_]u8{ 0x90, key, 100 });
    for (0..20) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    // All notes off: 46 ms into a release of a second they still sound.
    eng.handle_midi_event(&[_]u8{ 0xB0, 123, 0 });
    var chord_step: f32 = 0.0;
    for (0..16) |_| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        chord_step = @max(chord_step, steepest_step(&out_l));
    }
    try std.testing.expectEqual(@as(u32, 3), eng.voice_manager.active_count());
    // All sound off: gone within three blocks (8.7 ms), and without a step.
    eng.handle_midi_event(&[_]u8{ 0xB0, 120, 0 });
    var last = out_l[BLOCK_SIZE - 1];
    var steepest: f32 = 0.0;
    for (0..3) |_| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (out_l) |x| {
            steepest = @max(steepest, @abs(x - last));
            last = x;
        }
    }
    try std.testing.expectEqual(@as(u32, 0), eng.voice_manager.active_count());
    // The fade adds little to the steps the chord has by itself; cut at once, three notes would step by up to their sum.
    try std.testing.expect(steepest < 1.3 * chord_step);

    // The arpeggiator kept its keys after "all notes off" and went on playing them.
    eng.param_state.set_param(.env_release, 0.05);
    eng.param_state.set_param(.arp_on, 1.0);
    eng.process(&out_l, &out_r, BLOCK_SIZE); // the switch is read
    for ([_]u8{ 60, 64, 67 }) |key| eng.handle_midi_event(&[_]u8{ 0x90, key, 100 });
    const half_second: usize = @intFromFloat(0.5 * eng.sample_rate / BLOCK_SIZE);
    for (0..half_second) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(usize, 3), @as(usize, eng.part_at(0).arp.note_count));
    eng.handle_midi_event(&[_]u8{ 0xB0, 123, 0 });
    try std.testing.expectEqual(@as(usize, 0), @as(usize, eng.part_at(0).arp.note_count));
    for (0..half_second) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    var later: u32 = 0;
    for (0..2 * half_second) |_| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        later = @max(later, eng.voice_manager.active_count());
    }
    try std.testing.expectEqual(@as(u32, 0), later);
}

test "level: three oscillators at full level and full velocity stay clear of full scale" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    eng.param_state.set_param(.osc1_engine, 1.0); // saw
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.osc2_engine, 2.0); // square
    eng.param_state.set_param(.osc2_level, 1.0);
    eng.param_state.set_param(.osc3_engine, 3.0); // triangle
    eng.param_state.set_param(.osc3_level, 1.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 127 });

    var peak: f32 = 0.0;
    var output_buses: OutputBuses = .{};
    for (0..64) |_| {
        eng.process_multi(&output_buses, BLOCK_SIZE);
        for (output_buses.buses[0][0], output_buses.buses[0][1]) |l, r| {
            peak = @max(peak, @abs(l));
            peak = @max(peak, @abs(r));
        }
    }

    try std.testing.expect(peak > 0.1);
    // All three on their peak together are 4.8 dB over one oscillator: still 6 dB below full scale.
    try std.testing.expect(peak < 0.5);
}

test "master volume scales output" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });

    // Process one block at full volume
    var out_full: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var out_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    eng.process(&out_full, &out_r, BLOCK_SIZE);

    // Reset: create new engine at half volume
    const eng2 = try create_test_engine();
    defer destroy_test_engine(eng2);

    eng2.param_state.set_param(.master_volume, 0.5);
    eng2.handle_midi_event(&[_]u8{ 0x90, 69, 127 });

    var out_half: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var out_r2: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    eng2.process(&out_half, &out_r2, BLOCK_SIZE);

    // Half volume should be approximately half of full volume
    for (out_full, out_half) |full, half| {
        if (full != 0.0) {
            const ratio = half / full;
            try std.testing.expectApproxEqAbs(@as(f32, 0.5), ratio, 0.01);
        }
    }
}

test "every voice of the pool: output strictly bounded [-1, 1] with integrated limiter" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    // Open filter so saw harmonics are not attenuated
    eng.param_state.set_param(.filter_cutoff, 20000.0);

    // Fill every voice of the pool at max velocity, a key once in each
    // layer (the same key twice in a layer would fade its first note).
    sound_of_a_in_every_layer(eng);
    for (0..voice.MAX_VOICES) |i| strike_note(eng, i, 127);
    try std.testing.expectEqual(@as(u32, voice.MAX_VOICES), eng.voice_manager.active_count());

    // Process enough blocks for envelopes to reach sustain.
    // The integrated limiter (1/sqrt(N) compensation + the output stage) guarantees
    // output is always bounded [-1, +1] regardless of voice count.
    var peak: f32 = 0;
    for (0..200) |_| {
        var out_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
        var out_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
        eng.process(&out_l, &out_r, BLOCK_SIZE);

        for (out_l) |s| {
            try std.testing.expect(s >= -1.0 and s <= 1.0);
            if (@abs(s) > peak) peak = @abs(s);
        }
        for (out_r) |s| {
            try std.testing.expect(s >= -1.0 and s <= 1.0);
        }
    }
    std.debug.print("\n  [voice-comp] 128 voices peak: {d:.3}\n", .{peak});

    // With integrated limiter, output MUST be strictly bounded [-1, 1].
    // The output stage guarantees this: its last step is a bound at 1.
    try std.testing.expect(peak <= 1.0);
    // Verify we actually got meaningful output (not just silence)
    try std.testing.expect(peak > 0.1);
}

test "master gain: the volume turned and a note joining a held one make no step" {
    // A held sine. The volume jumps down and up again, then a second and a
    // third note come in far below it (they change the compensation for
    // the number of voices, and with it the level of the held note) and go
    // again. A step of any size is a bend of that size from one sample to
    // the next: before, the held note was cut by a third at the block in
    // which the second note began.
    const eng = try fx_test_engine();
    defer destroy_test_engine(eng);
    eng.handle_midi_event(&[_]u8{ 0x90, 93, 110 }); // 1760 Hz
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var last = [2]f32{ 0.0, 0.0 };
    var steady: f32 = 0.0;
    var turning: f32 = 0.0;
    var joining: f32 = 0.0;
    for (0..700) |block| {
        if (block == 200) eng.param_state.set_param(.master_volume, 0.4);
        if (block == 260) eng.param_state.set_param(.master_volume, 1.0);
        // Two octaves and more below the held note: what they add to the
        // bend themselves is a sixteenth of the held note's.
        if (block == 400) eng.handle_midi_event(&[_]u8{ 0x90, 45, 20 });
        if (block == 440) eng.handle_midi_event(&[_]u8{ 0x90, 40, 20 });
        if (block == 500) eng.handle_midi_event(&[_]u8{ 0x80, 45, 0 });
        if (block == 540) eng.handle_midi_event(&[_]u8{ 0x80, 40, 0 });
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (out_l) |value| {
            const bend = @abs(value - 2.0 * last[0] + last[1]);
            last[1] = last[0];
            last[0] = value;
            if (block >= 100 and block < 200) steady = @max(steady, bend);
            if (block >= 200 and block < 320) turning = @max(turning, bend);
            if (block >= 400 and block < 650) joining = @max(joining, bend);
        }
    }
    std.debug.print("\n[WP-091] master gain under a 1760 Hz sine: sharpest bend {d:.5} with the volume turned, {d:.5} with notes joining and leaving; {d:.5} steady\n", .{ turning, joining, steady });
    try std.testing.expect(steady > 0.0);
    try std.testing.expect(turning <= steady * 1.1);
    try std.testing.expect(joining <= steady * 1.25);
}

test "output stage: a sound below its knee leaves as it is on the bus, one above leaves bounded" {
    // Quiet: what `process` hands out is the master bus to the last bit,
    // as many samples later as the line of the stage is long, and the
    // stage is at rest.
    const quiet = try fx_test_engine();
    defer destroy_test_engine(quiet);
    quiet.handle_midi_event(&[_]u8{ 0x90, 69, 100 });
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var quiet_peak: f32 = 0.0;
    const late = output_stage_mod.LATENCY;
    var bus_before = [_][BLOCK_SIZE]f32{[_]f32{0.0} ** BLOCK_SIZE} ** 2;
    for (0..80) |_| {
        quiet.process(&out_l, &out_r, BLOCK_SIZE);
        inline for (.{ &out_l, &out_r }, 0..) |out, channel| {
            const bus = quiet.output_buses.buses[0][channel][0..BLOCK_SIZE];
            try std.testing.expectEqualSlices(f32, bus_before[channel][BLOCK_SIZE - late ..], out[0..late]);
            try std.testing.expectEqualSlices(f32, bus[0 .. BLOCK_SIZE - late], out[late..]);
            bus_before[channel] = bus.*;
        }
        for (out_l) |v| quiet_peak = @max(quiet_peak, @abs(v));
    }
    try std.testing.expect(quiet_peak > 0.1 and quiet_peak < 0.9);
    try std.testing.expect(quiet.output_stage.resting);

    // Loud: the same tone with every EQ band 12 dB up and three more notes
    // is far over full scale on the bus. Out of `process` no sample is above
    // 1, and after the first milliseconds none is above the limit of the
    // stage.
    const loud = try fx_test_engine();
    defer destroy_test_engine(loud);
    inline for (0..eq_mod.NUM_BANDS) |band| {
        loud.param_state.set_param(@enumFromInt(@intFromEnum(param.ParamID.eq_band_0_gain) + band), 12.0);
    }
    for ([_]u8{ 57, 69, 76, 81 }) |note| loud.handle_midi_event(&[_]u8{ 0x90, note, 127 });
    var bus_peak: f32 = 0.0;
    var out_peak: f32 = 0.0;
    var settled_peak: f32 = 0.0;
    for (0..200) |block| {
        loud.process(&out_l, &out_r, BLOCK_SIZE);
        for (loud.output_buses.buses[0][0][0..BLOCK_SIZE]) |v| bus_peak = @max(bus_peak, @abs(v));
        for (out_l, out_r) |l, r| {
            out_peak = @max(out_peak, @max(@abs(l), @abs(r)));
            if (block >= 40) settled_peak = @max(settled_peak, @max(@abs(l), @abs(r)));
        }
    }
    std.debug.print("\n[WP-091] output stage in the engine: {d:.2} on the bus, {d:.3} out, {d:.3} once it is in; {} samples at the last bound\n", .{ bus_peak, out_peak, settled_peak, loud.output_stage.clamped });
    try std.testing.expect(bus_peak > 1.5);
    try std.testing.expect(out_peak <= 1.0);
    try std.testing.expect(settled_peak <= output_stage_mod.LIMIT + 1.0e-3);
    try std.testing.expect(!loud.output_stage.resting);

    // All notes off: the stage leaves the signal and the engine comes to rest.
    for ([_]u8{ 57, 69, 76, 81 }) |note| loud.handle_midi_event(&[_]u8{ 0x80, note, 0 });
    for (0..600) |_| loud.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expect(loud.output_stage.resting);
}

test "plugin: the output stage is off unless switched on, and bounds the main bus when it is (#526)" {
    // The same loud chord as above, through the plugin's way: off, the
    // host gets the bus as it is (far over full scale, a float mix bus has
    // room); on, after the first milliseconds no sample is above the limit.
    var peaks: [2]f32 = undefined;
    for ([_]bool{ false, true }, 0..) |on, which| {
        const eng = try fx_test_engine();
        defer destroy_test_engine(eng);
        try std.testing.expectEqual(@as(f64, 0.0), eng.param_state.latest_value(@intFromEnum(param.ParamID.output_stage)));
        if (on) eng.param_state.set_param(.output_stage, 1.0);
        inline for (0..eq_mod.NUM_BANDS) |band| {
            eng.param_state.set_param(@enumFromInt(@intFromEnum(param.ParamID.eq_band_0_gain) + band), 12.0);
        }
        for ([_]u8{ 57, 69, 76, 81 }) |note| eng.handle_midi_event(&[_]u8{ 0x90, note, 127 });
        var buses: OutputBuses = .{};
        var settled: f32 = 0.0;
        for (0..200) |block| {
            eng.process_multi(&buses, BLOCK_SIZE);
            if (block < 40) continue;
            for (buses.buses[0]) |channel| {
                for (channel) |x| settled = @max(settled, @abs(x));
            }
        }
        peaks[which] = settled;
        try std.testing.expectEqual(on, !eng.output_stage.resting);
    }
    std.debug.print("\n[#526] plugin main bus: {d:.2} with the stage off, {d:.3} with it on\n", .{ peaks[0], peaks[1] });
    try std.testing.expect(peaks[0] > 1.5);
    try std.testing.expect(peaks[1] <= output_stage_mod.LIMIT + 1.0e-3);
}

test "plugin: the NaN guard replaces what is no number and leaves every number as it is (#526)" {
    var samples = [_]f32{ 0.5, std.math.nan(f32), -0.25, std.math.inf(f32), 1.5, -std.math.inf(f32), 0.0, -0.0, 1e-30, 3.0, std.math.floatMax(f32), -2.0 };
    const before = samples;
    try std.testing.expectEqual(@as(u32, 3), Engine.sanitize_samples(&samples));
    for (samples, before) |after, was| {
        if (std.math.isFinite(was)) {
            try std.testing.expectEqual(was, after);
        } else {
            try std.testing.expectEqual(@as(f32, 0.0), after);
        }
    }
}

// ── WP-091: NaN/Inf Guard Tests ──────────────────────────────────────

test "AC-4: NaN input produces silence output" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    var eq: error_queue_mod.ErrorQueue = .{};
    eng.error_queue = &eq;

    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });

    // Process one block to get active voice
    var out_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var out_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    eng.process(&out_l, &out_r, BLOCK_SIZE);

    // NaN and infinities where a fault of the engine leaves them, in front
    // of the guard. Written into the buses before process(), as this test
    // did, they were cleared before the guard saw them (#538, B1): it passed
    // with the guard taken out.
    eng.test_nan_into_stereo = true;
    eng.process(&out_l, &out_r, BLOCK_SIZE);

    for (out_l) |s| try std.testing.expect(std.math.isFinite(s));
    for (out_r) |s| try std.testing.expect(std.math.isFinite(s));
    // Silence where they were, which leaves as many samples later as the
    // line of the output stage is long. Without the guard the output stage
    // turns them into full scale (1.0 at all four: a click); finite they
    // are either way, which is all this test asked before.
    const late = output_stage_mod.LATENCY;
    for ([_]f32{ out_l[late], out_l[late + 1], out_r[late], out_r[late + 1] }) |s| try std.testing.expect(@abs(s) < 1e-6);
}

test "AC-1: NaN in process reports to error queue" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    var eq: error_queue_mod.ErrorQueue = .{};
    eng.error_queue = &eq;
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });

    var out_l: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var out_r: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    eng.test_nan_into_stereo = true;
    eng.process(&out_l, &out_r, BLOCK_SIZE);

    // Two NaN and two infinities: one report of four. The entry was only
    // looked at if there was one, and the test passed without any (B1).
    var reported: u32 = 0;
    while (eq.pop()) |entry| {
        try std.testing.expectEqual(error_queue_mod.AudioError.nan_detected, entry.code);
        reported += entry.detail;
    }
    try std.testing.expectEqual(@as(u32, 4), reported);
}

test "output stage: it runs with denormals flushed on every way out of the engine, and the caller has its own mode back" {
    // The test runner's threads flush denormals; a host's audio thread need
    // not. The state after reset: no flushing, every exception masked.
    const runner = denormals.enable();
    defer denormals.restore(runner);
    const of_a_host: denormals.State = if (builtin.cpu.arch == .x86_64) 0x1F80 else 0;

    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.output_stage, 1.0);
    eng.param_state.set_param(.env_release, 0.01);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var buses: OutputBuses = .{};
    for ([_]bool{ true, false }) |stereo| {
        output_stage_mod.test_seen = .{};
        denormals.restore(of_a_host);
        eng.handle_midi_event(&[_]u8{ 0x90, 69, 100 });
        var loudest: f32 = 0.0;
        var rested = false;
        // A second: the note, its release, and the engine at rest, where
        // the stage's line runs empty by another way.
        for (0..375) |b| {
            if (b == 100) eng.handle_midi_event(&[_]u8{ 0x80, 69, 0 });
            if (stereo) {
                eng.process(&out_l, &out_r, BLOCK_SIZE);
                for (out_l) |x| loudest = @max(loudest, @abs(x));
            } else {
                eng.process_multi(&buses, BLOCK_SIZE);
                for (buses.buses[0][0]) |x| loudest = @max(loudest, @abs(x));
            }
            rested = rested or eng.last_block_idle;
            try std.testing.expect(!denormals.enabled());
        }
        _ = denormals.enable();
        // The note sounded and the engine came to rest: both ways were gone.
        try std.testing.expect(loudest > 0.05);
        try std.testing.expect(rested);
        try std.testing.expect(output_stage_mod.test_seen.calls >= 375);
        try std.testing.expectEqual(@as(u32, 0), output_stage_mod.test_seen.unflushed);
    }
}

// ── Bug #22: Volume increase over time ───────────────────────────────

test "bug22: single sustained note level must stay constant over 2 seconds" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    // Play one note at full velocity
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 127 });

    const sr: f32 = 44100.0;
    const blocks_per_sec: usize = @intFromFloat(sr / @as(f32, BLOCK_SIZE));
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;

    // Skip attack+decay phase (first 0.2s = ~69 blocks)
    const warmup_blocks: usize = @intFromFloat(0.2 * sr / @as(f32, BLOCK_SIZE));
    for (0..warmup_blocks) |_| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
    }

    // Measure RMS over multiple blocks for phase-independent measurement.
    // Saw wave at 261.6Hz has period 168.6 samples vs block size 128 —
    // single-block peak depends on phase alignment (which samples land
    // near the saw's discontinuity). RMS is phase-invariant.
    const rms_blocks: usize = 4; // ~11.6ms, covers >1 full cycle at 261.6Hz

    // Measure sustain RMS at t=0.2s (baseline)
    var baseline_sum_sq: f64 = 0.0;
    for (0..rms_blocks) |_| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (out_l) |s| baseline_sum_sq += @as(f64, s) * @as(f64, s);
    }
    const baseline_rms: f32 = @floatCast(@sqrt(baseline_sum_sq / @as(f64, @floatFromInt(rms_blocks * BLOCK_SIZE))));

    std.debug.print("\n  [bug22] baseline RMS at 0.2s: {d:.6}\n", .{baseline_rms});
    std.debug.print("    active: {d}\n", .{eng.voice_manager.active_count()});

    // Process 2 more seconds, measure RMS every 0.5s
    var max_deviation: f32 = 0.0;
    for (0..4) |interval| {
        // Process 0.5s worth of blocks (minus rms_blocks we'll measure)
        const half_sec_blocks: usize = blocks_per_sec / 2;
        for (0..half_sec_blocks - rms_blocks) |_| {
            eng.process(&out_l, &out_r, BLOCK_SIZE);
        }

        // Measure RMS over multiple blocks
        var sum_sq: f64 = 0.0;
        for (0..rms_blocks) |_| {
            eng.process(&out_l, &out_r, BLOCK_SIZE);
            for (out_l) |s| sum_sq += @as(f64, s) * @as(f64, s);
        }
        const rms_val: f32 = @floatCast(@sqrt(sum_sq / @as(f64, @floatFromInt(rms_blocks * BLOCK_SIZE))));

        const deviation = @abs(rms_val - baseline_rms) / baseline_rms;
        if (deviation > max_deviation) max_deviation = deviation;

        const t = 0.7 + 0.5 * @as(f32, @floatFromInt(interval));
        std.debug.print("    RMS at {d:.1}s: {d:.6} (deviation: {d:.2}%)\n", .{ t, rms_val, deviation * 100.0 });
    }

    // RMS should not deviate more than 5% from baseline during sustain
    std.debug.print("    max deviation: {d:.2}%\n", .{max_deviation * 100.0});
    try std.testing.expect(max_deviation < 0.05);
}

/// The brutal cases of #359: each set up on a fresh engine, played and run
/// for two seconds. `round` lets a case move something every block.
const BrutalCase = struct {
    name: []const u8,
    setup: *const fn (eng: *Engine) void,
    notes: []const u8,
    each_block: ?*const fn (eng: *Engine, block: usize) void = null,
    /// Louder than full scale as it goes into the output stage, by intent.
    over_full_scale: bool = false,
};

fn bc1_setup(eng: *Engine) void {
    // C7, 16 unison voices, a fold: the most HF through a nonlinearity.
    eng.param_state.set_param(.osc1_engine, 1.0); // saw
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.osc1_uni_count, 16.0);
    eng.param_state.set_param(.osc1_warp1_mode, 7.0); // fold
    eng.param_state.set_param(.osc1_warp1_amount, 0.8);
}

fn bc2_setup(eng: *Engine) void {
    // A wavetable scanned while a saw modulates the phase of oscillator 2, high.
    eng.param_state.set_param(.osc1_engine, 7.0); // wavetable
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.osc2_engine, 1.0); // saw
    eng.param_state.set_param(.osc2_level, 1.0);
    eng.param_state.set_param(.osc2_xmod_mode, 1.0); // PM
    eng.param_state.set_param(.osc2_xmod_amount, 0.8);
}

fn bc2_block(eng: *Engine, block: usize) void {
    const t: f64 = @floatFromInt(block % 200);
    eng.param_state.set_param(.wt_frame_pos, t / 199.0);
}

fn bc3_setup(eng: *Engine) void {
    // Hard sync while the slave is detuned and the pitch wheel moves.
    eng.param_state.set_param(.osc1_engine, 1.0);
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.osc2_engine, 1.0);
    eng.param_state.set_param(.osc2_level, 1.0);
    eng.param_state.set_param(.osc2_sync, 1.0);
}

fn bc3_block(eng: *Engine, block: usize) void {
    const t: f64 = @floatFromInt(block % 100);
    eng.param_state.set_param(.osc2_detune, 100.0 + 2300.0 * t / 99.0);
    const bend: u14 = @intCast((block * 163) % 16384);
    eng.handle_midi_event(&[_]u8{ 0xE0, @intCast(bend & 0x7F), @intCast(bend >> 7) });
}

fn bc5_setup(eng: *Engine) void {
    // Three oscillators, ring modulation, the sub and noise at once.
    eng.param_state.set_param(.osc1_engine, 1.0); // saw
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.osc2_engine, 2.0); // square
    eng.param_state.set_param(.osc2_level, 1.0);
    eng.param_state.set_param(.osc2_xmod_mode, 2.0); // RM
    eng.param_state.set_param(.osc2_xmod_amount, 1.0);
    eng.param_state.set_param(.osc3_engine, 4.0); // noise
    eng.param_state.set_param(.osc3_level, 1.0);
    eng.param_state.set_param(.sub_level, 1.0);
}

fn bc4_setup(eng: *Engine) void {
    // A pulse as narrow as the PWM warp makes it (amount 1: the edge at 90 %
    // of the period), high, at Ultra: the narrowest pulse through 4x.
    eng.param_state.set_param(.quality_tier, 2.0); // ultra
    eng.param_state.set_param(.osc1_engine, 2.0); // square
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.osc1_warp1_mode, 4.0); // pwm
    eng.param_state.set_param(.osc1_warp1_amount, 1.0);
}

fn bc4_block(eng: *Engine, block: usize) void {
    // Mostly at the narrowest, now and then swept back and forth through it.
    const t: f64 = @floatFromInt(block % 120);
    eng.param_state.set_param(.osc1_warp1_amount, if (t < 60.0) 1.0 else 0.5 + 0.5 * @abs(t - 90.0) / 30.0);
}

const BRUTAL_CASES = [_]BrutalCase{
    .{ .name = "BC1 C7 + unison 16 + fold", .setup = bc1_setup, .notes = &.{96} },
    .{ .name = "BC2 wavetable scan + PM, high", .setup = bc2_setup, .notes = &.{ 91, 96 }, .each_block = bc2_block },
    .{ .name = "BC3 sync + moving detune + pitch bend", .setup = bc3_setup, .notes = &.{60}, .each_block = bc3_block },
    .{ .name = "BC4 narrowest PWM pulse at Ultra, high", .setup = bc4_setup, .notes = &.{ 84, 96 }, .each_block = bc4_block },
    .{ .name = "BC5 3 oscillators + RM + sub + noise", .setup = bc5_setup, .notes = &.{ 48, 55, 60, 64 } },
    .{ .name = "BC6 32 voices x unison 8 + fold", .setup = bc6_setup, .notes = &BC6_NOTES, .over_full_scale = true },
};

test "brutal cases: every one stays finite for two seconds and is never cut, through its filter and past it (#359 AC-ROB-6)" {
    // Past the filter as well: through it, 1 kHz as the engine has it, little
    // of the high cases is left. What goes into the output stage counts, not
    // only what comes out, as the stage lets nothing over its limit out: BC1
    // to BC5 stay under its knee, where it changes nothing. BC6, 32 notes at
    // full velocity, is over full scale there. The stage rounds its peaks and
    // turns it down: no sample over its limit, none cut off, and the wave
    // between the samples, which a converter clips at full scale, under that.
    // BC4: the pulse width is the PWM warp of an oscillator (the PWM switch
    // of the UI sets it since #540).
    const loudness = @import("../../presets/loudness.zig");
    const allocator = std.testing.allocator;
    const blocks: usize = 2 * 44100 / BLOCK_SIZE;
    const out = [2][]f32{ try allocator.alloc(f32, blocks * BLOCK_SIZE), try allocator.alloc(f32, blocks * BLOCK_SIZE) };
    defer for (out) |side| allocator.free(side);
    var held = true;
    std.debug.print("\n", .{});
    for (BRUTAL_CASES) |case| for ([_]f64{ 0.0, 1.0 }) |past_the_filter| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        case.setup(eng);
        eng.param_state.set_param(.filter_bypass, past_the_filter);
        for (case.notes) |n| eng.handle_midi_event(&[_]u8{ 0x90, n, 127 });
        var before: f32 = 0.0;
        var over_the_knee: usize = 0;
        var power: f64 = 0.0;
        var finite = true;
        for (0..blocks) |b| {
            if (case.each_block) |f| f(eng, b);
            const l = out[0][b * BLOCK_SIZE ..][0..BLOCK_SIZE];
            const r = out[1][b * BLOCK_SIZE ..][0..BLOCK_SIZE];
            eng.process(l, r, BLOCK_SIZE);
            for ([_][]const f32{ l, r }) |side| for (side) |x| {
                if (!std.math.isFinite(x)) finite = false;
                power += @as(f64, x) * x;
            };
            for (&eng.output_buses.buses[0]) |*side| for (side[0..BLOCK_SIZE]) |x| {
                if (!std.math.isFinite(x)) finite = false;
                before = @max(before, @abs(x));
                if (@abs(x) > output_stage_mod.KNEE) over_the_knee += 1;
            };
        }
        const level_db = 10.0 * @log10(power / @as(f64, @floatFromInt(2 * blocks * BLOCK_SIZE)) + 1e-30);
        var sample: f64 = 0.0;
        var wave: f64 = 0.0;
        for (out) |side| {
            for (side) |x| sample = @max(sample, @abs(x));
            // Faded out only for the wave between them: a sound broken off
            // swings over after its last sample, which is the end of the
            // recording and not the stage.
            for (side[side.len - 480 ..], 0..) |*x, i| x.* *= 1.0 - @as(f32, @floatFromInt(i + 1)) / 480.0;
            wave = @max(wave, loudness.oversampledPeak(side));
        }
        const cut = eng.output_stage.clamped;
        const good = finite and cut == 0 and sample <= output_stage_mod.LIMIT + 1.0e-6 and wave <= 1.0 and level_db > -60.0 and (before <= output_stage_mod.KNEE or case.over_full_scale);
        std.debug.print("[#359] {s}, {s}: {d:.3} before the output stage, {d:.2} % of the samples over its knee of 0.90, {d:.4} behind it and {d:.4} between the samples, {d} cut at full scale, RMS {d:.1} dB, finite {}{s}\n", .{
            case.name,
            if (past_the_filter > 0.0) "past the filter" else "through the filter",
            before,
            100.0 * @as(f64, @floatFromInt(over_the_knee)) / @as(f64, @floatFromInt(2 * blocks * BLOCK_SIZE)),
            sample,
            wave,
            cut,
            level_db,
            finite,
            if (good) "" else " FAILED",
        });
        held = held and good;
    };
    try std.testing.expect(held);
}

/// What a view of the oscillator scopes is like: its largest value and the
/// mean of its magnitudes (a square near 1, a saw near 0.5, silence 0).
fn scope_shape(view: *const [osc_scope_mod.POINTS]f32) struct { peak: f32, mean: f32 } {
    var peak: f32 = 0.0;
    var sum: f32 = 0.0;
    for (view) |v| {
        peak = @max(peak, @abs(v));
        sum += @abs(v);
    }
    return .{ .peak = peak, .mean = sum / @as(f32, osc_scope_mod.POINTS) };
}

/// What the UI is sent of the scopes after `blocks` more blocks: the reader
/// asks for a capture, the engine plays, the reader takes it.
fn scope_look(eng: *Engine, blocks: usize) [osc_scope_mod.OSC_COUNT][osc_scope_mod.POINTS]f32 {
    var views: [osc_scope_mod.OSC_COUNT][osc_scope_mod.POINTS]f32 = undefined;
    eng.osc_scope.views(&views);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (0..blocks) |_| eng.process(&l, &r, BLOCK_SIZE);
    eng.osc_scope.views(&views);
    return views;
}

test "osc scopes #540: each scope shows its own oscillator, on the block path and the sample path" {
    // The UI's three scopes drew the master's waveform. Here: a saw, a
    // square an octave up, and an oscillator that is off.
    inline for (.{ false, true }) |per_sample| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, 1.0); // saw
        eng.param_state.set_param(.osc1_level, 1.0);
        eng.param_state.set_param(.osc2_engine, 2.0); // square
        eng.param_state.set_param(.osc2_octave, 1.0);
        eng.param_state.set_param(.osc2_level, 0.5);
        eng.param_state.set_param(.osc3_level, 0.0);
        // A warp on oscillator 3 (which is off) takes the voice to the sample path.
        if (per_sample) {
            eng.param_state.set_param(.osc3_warp1_mode, 1.0);
            eng.param_state.set_param(.osc3_warp1_amount, 0.3);
        }
        eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });

        const views = scope_look(eng, 60);
        const saw = scope_shape(&views[0]);
        const square = scope_shape(&views[1]);
        const off = scope_shape(&views[2]);
        // The oscillators before their level: a saw and a square of full size,
        // whatever the levels are.
        try std.testing.expect(saw.peak > 0.8 and saw.peak < 1.3);
        try std.testing.expect(saw.mean > 0.35 and saw.mean < 0.65);
        try std.testing.expect(square.peak > 0.8 and square.peak < 1.3);
        try std.testing.expect(square.mean > 0.8);
        try std.testing.expectEqual(@as(f32, 0.0), off.peak);

        // Two periods each, though the square is an octave up: begun at a
        // rise, which lies before the first value, one more rise inside.
        var square_rises: usize = 0;
        for (1..osc_scope_mod.POINTS) |i| {
            if (views[1][i - 1] < 0.0 and views[1][i] >= 0.0) square_rises += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), square_rises);

        // The note ends: the scopes fall silent.
        eng.handle_midi_event(&[_]u8{ 0x80, 57, 0 });
        const after = scope_look(eng, 600);
        try std.testing.expectEqual(@as(f32, 0.0), scope_shape(&after[0]).peak);
        try std.testing.expectEqual(@as(f32, 0.0), scope_shape(&after[1]).peak);
    }
}

test "osc scopes: three unisons that go through the block are drawn as the voice loop draws them, at rest and at High" {
    for ([_]f64{ 0.0, 1.0 }) |tier| {
        var views: [2][osc_scope_mod.OSC_COUNT][osc_scope_mod.POINTS]f32 = undefined;
        for (&views, 0..) |*view, k| {
            const eng = try create_test_engine();
            defer destroy_test_engine(eng);
            if (k == 1) eng.test_unison_way = .loop;
            eng.param_state.set_param(.drift_amount, 0.0);
            eng.param_state.set_param(.quality_tier, tier);
            // Each of another wave, pitch and level: none is drawn for another.
            for ([_]param.ParamID{ .osc1_engine, .osc2_engine, .osc3_engine }, [_]f64{ 1.0, 2.0, 3.0 }) |id, v| eng.param_state.set_param(id, v);
            for ([_]param.ParamID{ .osc1_octave, .osc2_octave, .osc3_octave }, [_]f64{ 0.0, 1.0, -1.0 }) |id, v| eng.param_state.set_param(id, v);
            for ([_]param.ParamID{ .osc1_level, .osc2_level, .osc3_level }, [_]f64{ 0.6, 0.3, 0.2 }) |id, v| eng.param_state.set_param(id, v);
            for ([_]param.ParamID{ .osc1_uni_count, .osc2_uni_count, .osc3_uni_count }, [_]f64{ 16.0, 5.0, 7.0 }) |id, v| eng.param_state.set_param(id, v);
            eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
            view.* = scope_look(eng, 60);
            try std.testing.expectEqual(k == 0, eng.test_unison_runs > 0);
        }
        for (&views[0], &views[1], 1..) |*block, *loop, o| {
            var apart: f32 = 0.0;
            for (block, loop) |a, b| apart = @max(apart, @abs(a - b));
            std.debug.print("\n  scope of oscillator {d}, a unison, tier {d}: {e} from the loop's, peak {d:.3}\n", .{ o, tier, apart, scope_shape(loop).peak });
            try std.testing.expect(scope_shape(loop).peak > 0.1);
            try std.testing.expect(apart < 1e-3);
        }
    }
}

test "osc scopes #540: the note played last is the one shown" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 1.0);
    eng.param_state.set_param(.osc1_level, 1.0);

    eng.handle_midi_event(&[_]u8{ 0x90, 45, 100 }); // A2
    _ = scope_look(eng, 40);
    const low: f32 = @bitCast(eng.osc_scope.period_bits[0].load(.acquire));
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 100 }); // A4, two octaves up
    _ = scope_look(eng, 40);
    const high: f32 = @bitCast(eng.osc_scope.period_bits[0].load(.acquire));
    try std.testing.expectApproxEqRel(low / 4.0, high, 0.01);

    // The newest note ends: the older one, still held, is shown again.
    eng.handle_midi_event(&[_]u8{ 0x80, 69, 0 });
    _ = scope_look(eng, 600);
    const views = scope_look(eng, 40);
    const again: f32 = @bitCast(eng.osc_scope.period_bits[0].load(.acquire));
    try std.testing.expectApproxEqRel(low, again, 0.01);
    try std.testing.expect(scope_shape(&views[0]).peak > 0.8);
}

test "osc scopes #540: without a reader the engine writes nothing for them" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 1.0);
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    // The first capture, asked for from the start, ends; then nobody asks.
    for (0..20) |_| eng.process(&l, &r, BLOCK_SIZE);
    try std.testing.expect(!eng.osc_scope.want.load(.acquire));
    const head = eng.osc_scope.head.load(.acquire);
    for (0..200) |_| eng.process(&l, &r, BLOCK_SIZE);
    try std.testing.expectEqual(head, eng.osc_scope.head.load(.acquire));
}

test "the modulator: what the host routes in comes to the vocoders block by block, else silence (#451)" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    // Nothing routed: no modulator.
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expect(eng.modulator() == null);
    // A callback of two blocks from the host's sidechain, stereo: the mean
    // of the two, the first block first.
    var left: [2 * BLOCK_SIZE]f32 = undefined;
    var right: [2 * BLOCK_SIZE]f32 = undefined;
    for (&left, &right, 0..) |*l, *r, i| {
        l.* = @floatFromInt(i);
        r.* = -1.0;
    }
    eng.set_live_source(&left, &right);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    const first = eng.modulator().?;
    try std.testing.expectEqual(@as(f32, 0.5 * (0.0 - 1.0)), first[0]);
    try std.testing.expectEqual(@as(f32, 0.5 * (127.0 - 1.0)), first[127]);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    const second = eng.modulator().?;
    try std.testing.expectEqual(@as(f32, 0.5 * (128.0 - 1.0)), second[0]);
    // The callback over: silence again.
    eng.set_live_source(null, null);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expect(eng.modulator() == null);
}

// ── Reset of the chance (#513) ───────────────────────────────────────
// Every test here asks for a level in every take it plays: two silent takes
// are the same too (#614 passed its test while the engine fell silent).

/// The `reset` command as the WebSocket sends it (all notes and all sound
/// off on every channel, System Reset, every layer's defaults), or with
/// `chance_only` what loading a named preset sends.
pub fn reset_like_ws(eng: *Engine, chance_only: bool) void {
    if (chance_only) {
        eng.handle_midi_event(&[_]u8{ engine_zig.MIDI_SYSTEM_RESET, engine_zig.CHANCE_ONLY, 0 });
        return;
    }
    for (0..16) |ch| {
        const c: u8 = @intCast(ch);
        eng.handle_midi_event(&[_]u8{ 0xB0 | c, 120, 0 });
        eng.handle_midi_event(&[_]u8{ 0xB0 | c, 123, 0 });
    }
    eng.handle_midi_event(&[_]u8{ engine_zig.MIDI_SYSTEM_RESET, 0, 0 });
    for (eng.layer_states()) |state| state.reset_to_defaults();
}

fn run_blocks(eng: *Engine, n: usize) void {
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (0..n) |_| eng.process(&l, &r, BLOCK_SIZE);
}

/// Note 60 for `blocks` blocks into `out` (left, right one after the other
/// each block), let go, rung out. Its peak.
fn chance_take(eng: *Engine, out: []f32, blocks: usize) f32 {
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    var peak: f32 = 0;
    // The parameters set reach the note start with a block (configure_note_start).
    run_blocks(eng, 2);
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    for (0..blocks) |b| {
        eng.process(&l, &r, BLOCK_SIZE);
        @memcpy(out[2 * b * BLOCK_SIZE ..][0..BLOCK_SIZE], &l);
        @memcpy(out[(2 * b + 1) * BLOCK_SIZE ..][0..BLOCK_SIZE], &r);
        for (l, r) |a, c| peak = @max(peak, @max(@abs(a), @abs(c)));
    }
    eng.handle_midi_event(&[_]u8{ 0x80, 60, 0 });
    run_blocks(eng, 1500);
    return peak;
}

fn set_chance_patch(eng: *Engine) void {
    // Every place a note draws chance: the phases of the oscillators and of
    // the sub in RND, unison with random detune and phases, noise.
    eng.param_state.set_param(.osc1_engine, 1.0);
    eng.param_state.set_param(.osc1_phase_mode, 1.0);
    eng.param_state.set_param(.osc2_phase_mode, 1.0);
    eng.param_state.set_param(.osc2_engine, 2.0);
    eng.param_state.set_param(.osc2_level, 0.5);
    eng.param_state.set_param(.osc3_engine, 4.0);
    eng.param_state.set_param(.osc3_level, 0.3);
    eng.param_state.set_param(.noise_stereo, 1.0);
    eng.param_state.set_param(.sub_level, 0.5);
    eng.param_state.set_param(.osc1_uni_count, 4.0);
    eng.param_state.set_param(.osc1_uni_curve, 3.0);
    eng.param_state.set_param(.osc1_uni_phase, 1.0);
}

test "chance reset: the same patch sounds the same after a reset and after a preset load, and every take sounds (#513)" {
    const blocks = 40;
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    var takes: [4][2 * blocks * BLOCK_SIZE]f32 = undefined;
    var peaks: [4]f32 = undefined;
    // First take: as after power-up.
    set_chance_patch(eng);
    peaks[0] = chance_take(eng, &takes[0], blocks);
    // Without a reset the next note draws anew: another note.
    peaks[1] = chance_take(eng, &takes[1], blocks);
    // After a reset (the patch set again, as the suites do) and after a
    // preset load: the first take again.
    reset_like_ws(eng, false);
    run_blocks(eng, 30);
    set_chance_patch(eng);
    peaks[2] = chance_take(eng, &takes[2], blocks);
    reset_like_ws(eng, true);
    peaks[3] = chance_take(eng, &takes[3], blocks);
    var apart: f32 = 0;
    var same: f32 = 0;
    for (takes[0], takes[1], takes[2], takes[3]) |a, b, c, d| {
        apart = @max(apart, @abs(a - b));
        same = @max(same, @max(@abs(a - c), @abs(a - d)));
    }
    var ac: f32 = 0;
    var ad: f32 = 0;
    for (takes[0], takes[2], takes[3]) |a, c, d| {
        ac = @max(ac, @abs(a - c));
        ad = @max(ad, @abs(a - d));
    }
    std.debug.print("\n  chance reset: peaks {d:.3} {d:.3} {d:.3} {d:.3}, next note apart {d:.4}, after reset apart {e}, after preset apart {e}", .{ peaks[0], peaks[1], peaks[2], peaks[3], apart, ac, ad });
    for (peaks) |p| try std.testing.expect(p > 0.1);
    try std.testing.expect(apart > 0.01);
    try std.testing.expectEqual(@as(f32, 0.0), same);
}

test "chance reset: a note sounds after a reset, a preset load and a second reset, also when one rang out at the reset or came at once after it (#513)" {
    var out: [2 * 60 * BLOCK_SIZE]f32 = undefined;
    // In order: fresh; after a reset with nothing sounding; after a preset
    // load; after a second reset; a reset while a pad rings out (release 2 s)
    // and the note 0.3 s later; a note in the very block of the reset.
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    var peaks: [6]f32 = undefined;
    peaks[0] = chance_take(eng, &out, 60);
    reset_like_ws(eng, false);
    run_blocks(eng, 30);
    peaks[1] = chance_take(eng, &out, 60);
    reset_like_ws(eng, true);
    peaks[2] = chance_take(eng, &out, 60);
    reset_like_ws(eng, false);
    run_blocks(eng, 30);
    peaks[3] = chance_take(eng, &out, 60);
    // A pad: its release still sounds at the reset.
    eng.param_state.set_param(.env_release, 2.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 64, 100 });
    run_blocks(eng, 60);
    eng.handle_midi_event(&[_]u8{ 0x80, 64, 0 });
    run_blocks(eng, 5);
    reset_like_ws(eng, false);
    eng.param_state.set_param(.env_release, 2.0);
    run_blocks(eng, 103); // 0.3 s
    peaks[4] = chance_take(eng, &out, 60);
    // The note in the same block as the reset.
    eng.handle_midi_event(&[_]u8{ 0x90, 64, 100 });
    run_blocks(eng, 10);
    reset_like_ws(eng, false);
    peaks[5] = chance_take(eng, &out, 60);
    std.debug.print("\n  chance reset: fresh {d:.3}, reset {d:.3}, preset {d:.3}, second reset {d:.3}, reset while ringing {d:.3}, at once {d:.3}", .{ peaks[0], peaks[1], peaks[2], peaks[3], peaks[4], peaks[5] });
    for (peaks) |p| try std.testing.expect(p > 0.1);
}

test "system reset: the effects' motion starts again, two takes with chorus, phaser, delay, reverb and a FREE unison sound alike (#513)" {
    // The golden runs (2026-12-02): after a reset, chorus and
    // phaser went on from where their sweep was, and a pad moved by up to
    // 2.4 dB from one take to the next. Their motion starts again with a
    // reset; what their lines hold has rung out by then.
    const blocks = 60;
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    var takes: [3][2 * blocks * BLOCK_SIZE]f32 = undefined;
    var peaks: [3]f32 = undefined;
    const fx = struct {
        fn set(e: *Engine) void {
            e.param_state.set_param(.osc1_engine, 1.0);
            e.param_state.set_param(.fx_chorus_mix, 0.6);
            e.param_state.set_param(.fx_chorus_rate, 0.7);
            e.param_state.set_param(.fx_phaser_mix, 0.6);
            e.param_state.set_param(.fx_phaser_rate, 0.3);
            e.param_state.set_param(.fx_delay_mix, 0.3);
            e.param_state.set_param(.fx_reverb_mix, 0.3);
            // Unison 5 in FREE: each note starts where its voice stood.
            e.param_state.set_param(.osc1_phase_mode, 2.0);
            e.param_state.set_param(.osc1_uni_count, 5.0);
        }
    };
    fx.set(eng);
    peaks[0] = chance_take(eng, &takes[0], blocks);
    // Without a reset the sweeps go on: another take.
    peaks[1] = chance_take(eng, &takes[1], blocks);
    // After a reset (the patch set again, as the suites do): the first.
    reset_like_ws(eng, false);
    run_blocks(eng, 30);
    fx.set(eng);
    peaks[2] = chance_take(eng, &takes[2], blocks);
    var apart: f32 = 0;
    var after: f32 = 0;
    for (takes[0], takes[1], takes[2]) |a, b, c| {
        apart = @max(apart, @abs(a - b));
        after = @max(after, @abs(a - c));
    }
    std.debug.print("\n  effects' motion: peaks {d:.3} {d:.3} {d:.3}, next take apart {d:.4}, after a reset apart {e}", .{ peaks[0], peaks[1], peaks[2], apart, after });
    for (peaks) |p| try std.testing.expect(p > 0.03);
    try std.testing.expect(apart > 0.001);
    // Sample for sample: the chorus empty and at rest, every sweep from its
    // start, the phases of the voices at rest where they stand at power-up.
    // (The sweeps alone left 0.13 between the takes, the chorus emptied but
    // running 0.0066.)
    try std.testing.expectEqual(@as(f32, 0.0), after);
}

test "phase mode FREE: the first chord after a start and after a reset is no louder than in RND mode, every oscillator and the sub" {
    // The voices of a new pool all stood at phase 0: the first chord in
    // FREE mode had every voice and side voice in phase. RND is the
    // measure, at its highest over eight chords: both stand anywhere.
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    const Osc = struct { engine: param.ParamID, level: param.ParamID, mode: param.ParamID, count: param.ParamID };
    const oscs = [_]Osc{
        .{ .engine = .osc1_engine, .level = .osc1_level, .mode = .osc1_phase_mode, .count = .osc1_uni_count },
        .{ .engine = .osc2_engine, .level = .osc2_level, .mode = .osc2_phase_mode, .count = .osc2_uni_count },
        .{ .engine = .osc3_engine, .level = .osc3_level, .mode = .osc3_phase_mode, .count = .osc3_uni_count },
    };
    const chord = struct {
        fn peak(e: *Engine) f32 {
            // A block first: the notes take the phase mode it read.
            var l: [BLOCK_SIZE]f32 = undefined;
            var r: [BLOCK_SIZE]f32 = undefined;
            test_support.render_bus(e, &l, &r);
            for ([_]u8{ 48, 52, 55, 60, 64, 67, 71, 72 }) |k| e.handle_midi_event(&[_]u8{ 0x90, k, 110 });
            var highest: f32 = 0.0;
            for (0..60) |_| {
                test_support.render_bus(e, &l, &r);
                for (l, r) |x, y| highest = @max(highest, @max(@abs(x), @abs(y)));
            }
            e.handle_midi_event(&[_]u8{ 0xB0, 120, 0 });
            for (0..10) |_| test_support.render_bus(e, &l, &r);
            return highest;
        }
    };
    for (oscs, 0..) |o, at| {
        eng.param_state.set_param(.filter_cutoff, 20000.0);
        for (oscs, 0..) |other, k| eng.param_state.set_param(other.level, if (k == at) 1.0 else 0.0);
        eng.param_state.set_param(o.engine, 1.0);
        eng.param_state.set_param(o.count, 7.0);
        eng.param_state.set_param(o.mode, 1.0);
        var random: f32 = 0.0;
        for (0..8) |_| random = @max(random, chord.peak(eng));
        eng.param_state.set_param(o.mode, 2.0);
        // After power-up, then after a reset of a take that ran.
        const new = try create_test_engine();
        defer destroy_test_engine(new);
        new.param_state.set_param(.filter_cutoff, 20000.0);
        for (oscs, 0..) |other, k| new.param_state.set_param(other.level, if (k == at) 1.0 else 0.0);
        new.param_state.set_param(o.engine, 1.0);
        new.param_state.set_param(o.count, 7.0);
        new.param_state.set_param(o.mode, 2.0);
        const fresh = chord.peak(new);
        eng.handle_midi_event(&[_]u8{ engine_zig.MIDI_SYSTEM_RESET, 0, 0 });
        const after = chord.peak(eng);
        std.debug.print("\n  oscillator {d}: first chord in FREE {d:.4}, after a reset {d:.4}, RND at most {d:.4}\n", .{ at + 1, fresh, after, random });
        try std.testing.expect(fresh > 0.1);
        try std.testing.expectEqual(fresh, after);
        try std.testing.expect(fresh <= random);
    }
}

test "system reset: the effects' motion waits for the first note, however long that takes to come (#513)" {
    // The golden takes over the WebSocket (2026-12-02): silky_pad
    // with its chorus at 0.3 came out -42 dB apart from 16 ms on, and the
    // same without the chorus. The patch sets the chorus mix before the
    // note, the chorus wakes then and sweeps on, and how far it had come
    // at the note depended on how long the note took to come.
    const blocks = 60;
    const waits = [2]usize{ 40, 97 };
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    var takes: [2][2 * blocks * BLOCK_SIZE]f32 = undefined;
    var peaks: [2]f32 = undefined;
    const fx = struct {
        fn set(e: *Engine) void {
            e.param_state.set_param(.osc1_engine, 1.0);
            e.param_state.set_param(.fx_chorus_mix, 0.3);
            e.param_state.set_param(.fx_chorus_rate, 0.4);
            e.param_state.set_param(.fx_chorus_depth, 0.5);
            e.param_state.set_param(.fx_phaser_mix, 0.5);
            e.param_state.set_param(.fx_phaser_rate, 0.3);
            e.param_state.set_param(.fx_delay_mix, 0.3);
            e.param_state.set_param(.fx_reverb_mix, 0.3);
            // The first LFO in FREE mode on the cutoff (its route when the
            // matrix is empty): it ran on from the reset as the chorus did.
            e.param_state.set_param(.lfo_rate, 0.7);
            e.param_state.set_param(.lfo_depth, 0.8);
            e.param_state.set_param(.filter_cutoff, 1200.0);
        }
    };
    for (waits, 0..) |wait, k| {
        reset_like_ws(eng, false);
        fx.set(eng);
        // The patch is in, the effects are awake and faded in (more than
        // 100 ms, as over the WebSocket); the note comes later or sooner.
        run_blocks(eng, wait);
        peaks[k] = chance_take(eng, &takes[k], blocks);
    }
    var apart: f32 = 0;
    for (takes[0], takes[1]) |a, b| apart = @max(apart, @abs(a - b));
    std.debug.print("\n  effects' motion waits: peaks {d:.3} {d:.3}, apart after {d} and {d} blocks of waiting {e}", .{ peaks[0], peaks[1], waits[0], waits[1], apart });
    for (peaks) |p| try std.testing.expect(p > 0.03);
    // Sample for sample (with the sweeps running from the moment the patch
    // was set: see the counter-check in the PR).
    try std.testing.expectEqual(@as(f32, 0.0), apart);
}

test "a note inside a block: the same take wherever in its block the note falls, chorus, unison and attack (#513)" {
    // The audio callback cuts a block at every message: a note at sample
    // 37 or 91 of a period starts a part of 91 or 37 samples, then whole
    // ones. Everything that counts by calls instead of samples parts the
    // two takes: the chorus held its gains for whole calls after waking
    // (7.6e-3 apart from the 891st sample).
    const blocks = 40;
    const Variant = struct { name: []const u8, chorus: bool, unison: bool, attack: bool };
    for ([_]Variant{
        .{ .name = "saw", .chorus = false, .unison = false, .attack = false },
        .{ .name = "saw + chorus", .chorus = true, .unison = false, .attack = false },
        .{ .name = "saw + unison 5", .chorus = false, .unison = true, .attack = false },
        .{ .name = "saw + attack 0.4", .chorus = false, .unison = false, .attack = true },
        .{ .name = "all", .chorus = true, .unison = true, .attack = true },
    }) |v| {
        var takes: [2][blocks * BLOCK_SIZE]f32 = undefined;
        for ([_]u32{ 37, 91 }, 0..) |s, k| {
            const eng = try create_test_engine();
            defer destroy_test_engine(eng);
            eng.param_state.set_param(.osc1_engine, 1.0);
            if (v.chorus) {
                eng.param_state.set_param(.fx_chorus_mix, 0.3);
                eng.param_state.set_param(.fx_chorus_rate, 0.4);
                eng.param_state.set_param(.fx_chorus_depth, 0.5);
            }
            if (v.unison) eng.param_state.set_param(.osc1_uni_count, 5.0);
            if (v.attack) eng.param_state.set_param(.env_attack, 0.4);
            var l: [BLOCK_SIZE]f32 = undefined;
            var r: [BLOCK_SIZE]f32 = undefined;
            run_blocks(eng, 40);
            eng.process(l[0..s], r[0..s], s);
            eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
            // From the note on: the rest of its period, then whole periods,
            // into one row from the note's sample.
            var at: usize = 0;
            const rest: u32 = @as(u32, @intCast(BLOCK_SIZE)) - s;
            eng.process(l[0..rest], r[0..rest], rest);
            @memcpy(takes[k][0..rest], l[0..rest]);
            at = rest;
            while (at + BLOCK_SIZE <= takes[k].len) : (at += BLOCK_SIZE) {
                eng.process(&l, &r, BLOCK_SIZE);
                @memcpy(takes[k][at..][0..BLOCK_SIZE], &l);
            }
            @memset(takes[k][at..], 0.0);
        }
        const n = takes[0].len - BLOCK_SIZE;
        var apart: f32 = 0;
        var first: usize = n;
        var late: f32 = 0;
        var peak: f32 = 0;
        for (takes[0][0..n], takes[1][0..n], 0..) |a, b, i| {
            const d = @abs(a - b);
            if (d > 0 and first == n) first = i;
            apart = @max(apart, d);
            if (i > n / 2) late = @max(late, d);
            peak = @max(peak, @abs(a));
        }
        std.debug.print("\n  note at 37 against 91 in its block, {s}: peak {d:.3}, apart {e:.2} (first at {d}), in the second half {e:.2}", .{ v.name, peak, apart, first, late });
        try std.testing.expect(peak > 0.03);
        // Where the blocks end changes nothing, with a unison either: its
        // phases are whole numbers (dsp/turns.zig).
        try std.testing.expectEqual(@as(f32, 0.0), apart);
    }
}

test "a note inside a block: a unison held for ten seconds is the same take wherever in its block the note falls" {
    // Some 3450 blocks, which end elsewhere in the two takes: what a phase
    // lost at each of them would add up.
    const SAMPLES = 10 * 44_100;
    const takes = [2][]f32{ try std.testing.allocator.alloc(f32, SAMPLES + BLOCK_SIZE), try std.testing.allocator.alloc(f32, SAMPLES + BLOCK_SIZE) };
    defer for (takes) |take| std.testing.allocator.free(take);
    for ([_]u8{ 24, 96 }) |key| {
        for ([_]u32{ 37, 91 }, takes) |s, take| {
            const eng = try create_test_engine();
            defer destroy_test_engine(eng);
            const ID = param.ParamID;
            for ([_]ID{ .osc1_engine, .osc2_engine, .osc3_engine }) |id| eng.param_state.set_param(id, 1.0);
            for ([_]ID{ .osc1_level, .osc2_level, .osc3_level }) |id| eng.param_state.set_param(id, 0.3);
            for ([_]ID{ .osc1_uni_count, .osc2_uni_count, .osc3_uni_count }, [_]f64{ 16.0, 7.0, 2.0 }) |id, n| eng.param_state.set_param(id, n);
            // Both keys at their level, not the high one behind the filter.
            eng.param_state.set_param(.filter_bypass, 1.0);
            eng.param_state.set_param(.env_sustain, 1.0);
            var l: [BLOCK_SIZE]f32 = undefined;
            var r: [BLOCK_SIZE]f32 = undefined;
            run_blocks(eng, 40);
            eng.process(l[0..s], r[0..s], s);
            eng.handle_midi_event(&[_]u8{ 0x90, key, 100 });
            const runs = eng.test_unison_runs;
            var at: usize = BLOCK_SIZE - s;
            eng.process(take[0..at], r[0..at], @intCast(at));
            while (at < SAMPLES) : (at += BLOCK_SIZE) eng.process(take[at..][0..BLOCK_SIZE], &r, BLOCK_SIZE);
            try std.testing.expect(eng.test_unison_runs - runs > SAMPLES / BLOCK_SIZE);
        }
        var peak: f32 = 0.0;
        var early: f32 = 0.0;
        var late: f32 = 0.0;
        for (takes[0][0..SAMPLES], takes[1][0..SAMPLES], 0..) |a, b, i| {
            peak = @max(peak, @abs(a));
            const most = if (i < SAMPLES / 10) &early else &late;
            most.* = @max(most.*, @abs(a - b));
        }
        std.debug.print("\n  ten seconds of key {d}: peak {d:.3}, apart {e} in the first, {e} after it\n", .{ key, peak, early, late });
        try std.testing.expect(peak > 0.03);
        try std.testing.expectEqual(@as(f32, 0.0), early);
        try std.testing.expectEqual(@as(f32, 0.0), late);
    }
}

/// phaser_motion_pad as the golden run sends it (2026-12-02): `reset`
/// (all notes off, System Reset, the parameters to their defaults), then the
/// patch and its variant, then the chord of pad_sustained.
const PMP_DRY = [_]struct { u16, f64 }{
    .{ 5, 0.8 },
    .{ 10, 1.0 },
    .{ 13, 1.0 },
    .{ 11, 0.0 },
    .{ 12, 0.0 },
    .{ 18, 0.0 },
    .{ 23, 0.0 },
    .{ 20, 1.0 },
    .{ 27, 0.0 },
    .{ 26, 0.0 },
    .{ 194, 0.0 },
    .{ 30, 0.0 },
    .{ 31, 20000.0 },
    .{ 32, 0.0 },
    .{ 33, 0.0 },
    .{ 39, 0.0 },
    .{ 48, 0.0 },
    .{ 45, 20000.0 },
    .{ 46, 0.0 },
    .{ 40, 0.01 },
    .{ 41, 0.3 },
    .{ 42, 1.0 },
    .{ 43, 0.1 },
    .{ 51, 0.0 },
    .{ 52, 0.0 },
    .{ 61, 0.0 },
    .{ 65, 0.0 },
    .{ 72, 0.0 },
    .{ 10, 1.0 },
    .{ 13, 0.6 },
    .{ 11, 0.2 },
    .{ 12, 0.0 },
    .{ 15, 1.0 },
    .{ 18, 0.4 },
    .{ 16, -0.2 },
    .{ 17, 1.0 },
    .{ 155, 5.0 },
    .{ 156, 15.0 },
    .{ 157, 1.0 },
    .{ 160, 0.8 },
    .{ 161, 3.0 },
    .{ 162, 10.0 },
    .{ 163, 1.0 },
    .{ 166, 0.8 },
    .{ 27, 0.0 },
    .{ 20, 4.0 },
    .{ 23, 0.03 },
    .{ 30, 4.0 },
    .{ 31, 3000.0 },
    .{ 32, 0.5 },
    .{ 33, 0.0 },
    .{ 68, 0.25 },
    .{ 69, 0.3 },
    .{ 70, 0.4 },
    .{ 40, 0.5 },
    .{ 41, 1.0 },
    .{ 42, 0.8 },
    .{ 43, 0.8 },
    .{ 5, 0.7552487010287388 },
};
const PMP_SLOW = [_]struct { u16, f64 }{
    .{ 5, 0.8 },
    .{ 10, 1.0 },
    .{ 13, 1.0 },
    .{ 11, 0.0 },
    .{ 12, 0.0 },
    .{ 18, 0.0 },
    .{ 23, 0.0 },
    .{ 20, 1.0 },
    .{ 27, 0.0 },
    .{ 26, 0.0 },
    .{ 194, 0.0 },
    .{ 30, 0.0 },
    .{ 31, 20000.0 },
    .{ 32, 0.0 },
    .{ 33, 0.0 },
    .{ 39, 0.0 },
    .{ 48, 0.0 },
    .{ 45, 20000.0 },
    .{ 46, 0.0 },
    .{ 40, 0.01 },
    .{ 41, 0.3 },
    .{ 42, 1.0 },
    .{ 43, 0.1 },
    .{ 51, 0.0 },
    .{ 52, 0.0 },
    .{ 61, 0.0 },
    .{ 65, 0.0 },
    .{ 72, 0.0 },
    .{ 10, 1.0 },
    .{ 13, 0.6 },
    .{ 11, 0.2 },
    .{ 12, 0.0 },
    .{ 15, 1.0 },
    .{ 18, 0.4 },
    .{ 16, -0.2 },
    .{ 17, 1.0 },
    .{ 155, 5.0 },
    .{ 156, 15.0 },
    .{ 157, 1.0 },
    .{ 160, 0.8 },
    .{ 161, 3.0 },
    .{ 162, 10.0 },
    .{ 163, 1.0 },
    .{ 166, 0.8 },
    .{ 27, 0.0 },
    .{ 20, 4.0 },
    .{ 23, 0.03 },
    .{ 30, 4.0 },
    .{ 31, 3000.0 },
    .{ 32, 0.5 },
    .{ 33, 0.0 },
    .{ 68, 0.25 },
    .{ 69, 0.3 },
    .{ 70, 0.4 },
    .{ 40, 0.5 },
    .{ 41, 1.0 },
    .{ 42, 0.8 },
    .{ 43, 0.8 },
    .{ 5, 0.7552487010287388 },
    .{ 55, 1.0 },
    .{ 51, 0.35 },
    .{ 52, 0.35 },
    .{ 33, 0.24 },
    .{ 32, 0.575 },
};

fn pmp_take(eng: *Engine, cmds: []const struct { u16, f64 }, out: []f32, offset: u32) void {
    for (0..16) |ch| {
        eng.handle_midi_event(&[_]u8{ 0xB0 | @as(u8, @intCast(ch)), 123, 0 });
        eng.handle_midi_event(&[_]u8{ 0xB0 | @as(u8, @intCast(ch)), 120, 0 });
    }
    eng.handle_midi_event(&[_]u8{ engine_zig.MIDI_SYSTEM_RESET, 0, 0 });
    eng.param_state.reset_to_defaults();
    for (cmds) |c| eng.param_state.set_param(@enumFromInt(c[0]), c[1]);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (0..20) |_| eng.process(&l, &r, BLOCK_SIZE);
    // The chord `offset` samples into a block, as notes_plan places it by
    // the clock (the engine splits its blocks at events); recorded from it.
    if (offset > 0) eng.process(l[0..offset], r[0..offset], offset);
    for ([_]u8{ 55, 60, 64 }) |n| eng.handle_midi_event(&[_]u8{ 0x90, n, 70 });
    const rest: u32 = @as(u32, @intCast(BLOCK_SIZE)) - offset;
    eng.process(l[0..rest], r[0..rest], rest);
    @memcpy(out[0..rest], l[0..rest]);
    var at: usize = rest;
    while (at + BLOCK_SIZE <= out.len) : (at += BLOCK_SIZE) {
        eng.process(&l, &r, BLOCK_SIZE);
        @memcpy(out[at..][0..BLOCK_SIZE], &l);
    }
    @memset(out[at..], 0.0);
    for ([_]u8{ 55, 60, 64 }) |n| eng.handle_midi_event(&[_]u8{ 0x80, n, 0 });
    for (0..800) |_| eng.process(&l, &r, BLOCK_SIZE);
}

test "system reset: phaser_motion_pad as the golden run plays it, two takes in a row are sample for sample the same wherever the chord falls in its block, dry and slow_mod (#513)" {
    const blocks = 400;
    for ([_][]const struct { u16, f64 }{ &PMP_DRY, &PMP_SLOW }, [_][]const u8{ "dry", "slow_mod" }) |cmds, name| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        var takes: [2][blocks * BLOCK_SIZE]f32 = undefined;
        // As two takes over the WebSocket: the chord lands elsewhere in its block.
        pmp_take(eng, cmds, &takes[0], 37);
        pmp_take(eng, cmds, &takes[1], 91);
        var peak: f32 = 0.0;
        var apart: f32 = 0.0;
        var first: usize = takes[0].len;
        const n_cmp = takes[0].len - BLOCK_SIZE;
        for (takes[0][0..n_cmp], takes[1][0..n_cmp], 0..) |a, b, n| {
            peak = @max(peak, @abs(a));
            const d = @abs(a - b);
            if (d > apart) apart = d;
            if (d > 0.0 and first == takes[0].len) first = n;
        }
        std.debug.print("\n  phaser_motion_pad {s}: peak {d:.3}, apart {e:.2} ({d:.3} of the peak), first at {d}", .{ name, peak, apart, apart / @max(peak, 1e-9), first });
        try std.testing.expect(peak > 0.01);
        // dry: to the bit. slow_mod: the modulation matrix works its amounts
        // out once a block and ramps between them, and those corners lie
        // where the blocks fall (1.2e-6 of the peak over this second); the
        // phaser filter's own steps were 2.4e-3 of it.
        if (std.mem.eql(u8, name, "dry")) {
            try std.testing.expectEqual(@as(f32, 0.0), apart);
        } else {
            try std.testing.expect(apart / peak < 1.0e-5);
        }
    }
}

test "voices: what a note reads when it starts is there after a change at rest" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for (0..64) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    // From the host, the engine at rest; a block later, before any note.
    const counts = [_]param.ParamID{ .osc1_uni_count, .osc2_uni_count, .osc3_uni_count };
    const phases = [_]param.ParamID{ .osc1_uni_phase, .osc2_uni_phase, .osc3_uni_phase };
    for (counts, phases, 0..) |count, phase, o| {
        eng.set_param_rt(@intFromEnum(count), 7.0);
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        try std.testing.expectEqual(@as(usize, 7), eng.voice_manager.uni_count[0][o]);
        eng.set_param_rt(@intFromEnum(phase), 0.25);
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        try std.testing.expectEqual(@as(f32, 0.25), eng.voice_manager.uni_phase[0][o]);
    }
    eng.set_param_rt(@intFromEnum(param.ParamID.sub_octave), 2.0);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(f32, 8.0), eng.voice_manager.sub_divs[0]);
}

test "voices: what was set at rest in a layer that was off is there when the layer is switched on at rest" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for (0..64) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    const b = &eng.parts[1];
    eng.set_param_rt_of(b, @intFromEnum(param.ParamID.osc1_uni_count), 7.0);
    eng.set_param_rt_of(b, @intFromEnum(param.ParamID.osc1_phase_mode), 1.0);
    eng.set_param_rt_of(b, @intFromEnum(param.ParamID.lfo_rate), 7.5);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    eng.set_param_rt_of(b, @intFromEnum(param.ParamID.layer_on), 1.0);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expect(eng.last_block_idle);
    try std.testing.expectEqual(@as(usize, 7), eng.voice_manager.uni_count[1][0]);
    try std.testing.expectEqual(@as(u2, 1), eng.voice_manager.phase_modes[1][0]);
    try std.testing.expectEqual(@as(f32, 7.5), b.lfo_pool.lfos[0].rate);
}
