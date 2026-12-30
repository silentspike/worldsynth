//! The engine's tests: LFOs, the matrix, envelopes, wheels, macros, tempo, the mod recorder.
//! Moved out of engine.zig unchanged (2026-11-26): a file for each part of
//! the engine, so that work on different parts does not meet at the end of
//! one file. A new test goes into the file of its part.

const lfo_mod = @import("../../dsp/lfo.zig");
const param = @import("../param.zig");
const std = @import("std");

const engine_zig = @import("../engine.zig");
const block_engines = @import("../block_engines.zig");
const physical_mod = @import("../../dsp/engines/physical.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;
const OutputBuses = engine_zig.OutputBuses;

const test_support = @import("support.zig");
const band_energy = test_support.band_energy;
const block_rate_sidebands_db = test_support.block_rate_sidebands_db;
const create_test_engine = test_support.create_test_engine;
const destroy_test_engine = test_support.destroy_test_engine;
const fx_test_engine = test_support.fx_test_engine;
const set_gesture = test_support.set_gesture;
const sine_test_engine = test_support.sine_test_engine;

test "step LFO: the count of steps reaches both LFOs of the layer, and the steps sound in it (#527)" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    const step_seq: f64 = @floatFromInt(@intFromEnum(lfo_mod.Waveform.step_seq));
    eng.set_param_rt(@intFromEnum(param.ParamID.lfo_waveform), step_seq);
    eng.set_param_rt(@intFromEnum(param.ParamID.lfo2_waveform), step_seq);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    const part = eng.part_at(0);
    // A new sound runs through eight, as before the count was a parameter.
    try std.testing.expectEqual(@as(u8, 8), part.lfo_pool.lfos[0].step_count);
    for ([_][2]f64{ .{ 16, 16 }, .{ 3, 3 }, .{ 0, 1 }, .{ 40, 16 }, .{ 11.6, 12 } }) |case| {
        eng.set_param_rt(@intFromEnum(param.ParamID.lfo_step_count), case[0]);
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        try std.testing.expectEqual(@as(u8, @intFromFloat(case[1])), part.lfo_pool.lfos[0].step_count);
        try std.testing.expectEqual(@as(u8, @intFromFloat(case[1])), part.lfo_pool.lfos[1].step_count);
    }
    // The steps the UI sends are the ones the sequencer plays: four steps,
    // a quarter of the cycle each.
    eng.set_param_rt(@intFromEnum(param.ParamID.lfo_step_count), 4);
    const levels = [_]f64{ 0.0, 1.0, 0.25, 0.75 };
    for (levels, 0..) |level, i| eng.set_param_rt(@intCast(param.LFO_STEP_BASE + i), level);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    for (levels, 0..) |level, i| try std.testing.expectEqual(@as(f32, @floatCast(level)), part.lfo_pool.lfos[0].steps[i]);
    var lfo = part.lfo_pool.lfos[0];
    lfo.rate = 1.0;
    lfo.depth = 1.0;
    lfo.polarity = .unipolar;
    lfo.step_smooth = 0.0;
    lfo.phase = 0.0;
    const sr: f32 = 1000.0;
    var seen: [4]f32 = undefined;
    for (0..1000) |n| {
        const v = lfo.process_sample(sr);
        if (n % 250 == 125) seen[n / 250] = v;
    }
    for (levels, seen) |want, got| try std.testing.expectApproxEqAbs(@as(f32, @floatCast(want)), got, 1e-3);
}

test "LFO waveforms: each number reaches both LFOs of the layer as its own wave, the smooth random one too (WP-037)" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    const part = eng.part_at(0);
    const P = param.ParamID;
    const waves = @typeInfo(lfo_mod.Waveform).@"enum".fields.len;
    // The range of the parameter ends with the list of waveforms.
    try std.testing.expectEqual(@as(f64, waves - 1), param.spec(.lfo_waveform).max);
    try std.testing.expectEqual(@as(f64, waves - 1), param.spec(.lfo2_waveform).max);
    for (0..waves) |k| {
        const other = (k + 3) % waves;
        eng.set_param_rt(@intFromEnum(P.lfo_waveform), @floatFromInt(k));
        eng.set_param_rt(@intFromEnum(P.lfo2_waveform), @floatFromInt(other));
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        try std.testing.expectEqual(@as(lfo_mod.Waveform, @enumFromInt(k)), part.lfo_pool.lfos[0].waveform);
        try std.testing.expectEqual(@as(lfo_mod.Waveform, @enumFromInt(other)), part.lfo_pool.lfos[1].waveform);
    }
}

test "at rest: a free-running LFO keeps its place" {
    // With depth the LFO is rendered sample by sample in a full block and
    // only moved on at rest: the two ways of counting agree to the last
    // bits of a double.
    const rested = try create_test_engine();
    defer destroy_test_engine(rested);
    const reference = try create_test_engine();
    defer destroy_test_engine(reference);
    reference.allow_idle = false;
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for ([_]*Engine{ rested, reference }) |eng| {
        eng.param_state.set_param(.lfo_rate, 3.7);
        eng.param_state.set_param(.lfo_depth, 0.4);
        // A note first: before it the LFO waits at its start (#513), after
        // it it runs free, through the rest that follows.
        eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        eng.handle_midi_event(&[_]u8{ 0x80, 60, 0 });
    }
    for (0..500) |i| {
        const n: u32 = if (i % 3 == 0) 128 else 29;
        rested.process(&out_l, &out_r, n);
        reference.process(&out_l, &out_r, n);
    }
    try std.testing.expect(rested.last_block_idle);
    const ref_lfo = &reference.part_at(0).lfo_pool.lfos[0];
    const rested_lfo = &rested.part_at(0).lfo_pool.lfos[0];
    try std.testing.expectApproxEqAbs(ref_lfo.phase, rested_lfo.phase, 1e-9);
}

test "LFO, chaos and drift follow the samples rendered, not the number of calls" {
    // The same second of audio, once in blocks of 128 and once in the 32-frame
    // periods of a low-latency device.
    const whole = try create_test_engine();
    defer destroy_test_engine(whole);
    const split = try create_test_engine();
    defer destroy_test_engine(split);
    for ([_]*Engine{ whole, split }) |eng| {
        eng.param_state.set_param(.osc1_engine, 1.0);
        eng.param_state.set_param(.lfo_rate, 3.0);
        eng.param_state.set_param(.lfo_depth, 0.8);
        eng.param_state.set_param(.drift_amount, 0.5);
        eng.handle_midi_event(&[_]u8{ 0x90, 57, 110 });
    }
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    const blocks = 344; // about one second at 44.1 kHz
    for (0..blocks) |_| whole.process(&out_l, &out_r, BLOCK_SIZE);
    for (0..blocks * 4) |_| split.process(out_l[0..32], out_r[0..32], 32);

    // Three cycles per second: after one second both LFOs are at the same phase.
    try std.testing.expectApproxEqAbs(whole.part_at(0).lfo_pool.lfos[0].phase, split.part_at(0).lfo_pool.lfos[0].phase, 1e-9);
    try std.testing.expectEqual(whole.part_at(0).chaos_osc.x, split.part_at(0).chaos_osc.x);
    try std.testing.expectEqual(whole.drift.states[0].value, split.drift.states[0].value);
    try std.testing.expectEqual(whole.drift.states[5].rng, split.drift.states[5].rng);
}

test "chaos and the envelope follower rest until a modulation slot reads them" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 1.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 57, 110 });
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;

    const chaos_start = eng.part_at(0).chaos_osc.x;
    for (0..20) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(chaos_start, eng.part_at(0).chaos_osc.x);
    try std.testing.expectEqual(@as(f32, 0.0), eng.part_at(0).env_follow_value);

    // Slot 0: chaos (source 2) to cutoff, slot 1: envelope follower (source 3) to cutoff.
    const slot0 = param.MOD_MATRIX_BASE;
    const slot1 = param.MOD_MATRIX_BASE + param.MOD_MATRIX_SLOT_STRIDE;
    eng.param_state.set_param(@enumFromInt(slot0), 2.0);
    eng.param_state.set_param(@enumFromInt(slot0 + 2), 0.5);
    eng.param_state.set_param(@enumFromInt(slot1), 3.0);
    eng.param_state.set_param(@enumFromInt(slot1 + 2), 0.5);
    for (0..20) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expect(eng.part_at(0).chaos_osc.x != chaos_start);
    try std.testing.expect(eng.part_at(0).env_follow_value > 0.0);
}

test "macros: a macro is a source of the matrix, does nothing at zero and leaves the second LFO alone" {
    // The eight macro knobs of the UI were sent on 130 to 137. 130 to 132
    // are waveform, rate and depth of the second LFO, 133 to 137 nobody
    // read: Macro 3 turned up the depth of an LFO, the others did nothing.
    const eng = try fx_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.master_volume, 0.2);
    // Slot 0: Macro 1 (source 6) to the level (target 3), down by four fifths.
    const slot0 = param.MOD_MATRIX_BASE;
    eng.param_state.set_param(@enumFromInt(slot0), 6.0);
    eng.param_state.set_param(@enumFromInt(slot0 + 1), 3.0);
    eng.param_state.set_param(@enumFromInt(slot0 + 2), -0.8);
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 100 });
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var level: [3]f64 = undefined;
    for ([_]f64{ 0.0, 1.0, 0.5 }, &level) |knob, *measured| {
        eng.param_state.set_param(.macro_1, knob);
        for (0..200) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
        var energy: f64 = 0.0;
        for (0..100) |_| {
            eng.process(&out_l, &out_r, BLOCK_SIZE);
            for (out_l) |value| energy += @as(f64, value) * value;
        }
        measured.* = @sqrt(energy / @as(f64, @floatFromInt(100 * BLOCK_SIZE)));
    }
    std.debug.print("\n[WP-123] Macro 1 routed to the level with -0.8: level {d:.4} at 0, {d:.4} at 1, {d:.4} at 0.5\n", .{ level[0], level[1], level[2] });
    // The level of the voice goes from 1 to 0.2 (the matrix moves it by its amount), linearly with the knob.
    try std.testing.expectApproxEqRel(@as(f64, 0.2), level[1] / level[0], 0.03);
    try std.testing.expectApproxEqRel(@as(f64, 0.6), level[2] / level[0], 0.03);

    // Another macro, not routed anywhere, changes nothing.
    eng.param_state.set_param(.macro_1, 0.0);
    eng.param_state.set_param(.macro_3, 1.0);
    for (0..200) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    var energy: f64 = 0.0;
    for (0..100) |_| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (out_l) |value| energy += @as(f64, value) * value;
    }
    try std.testing.expectApproxEqRel(level[0], @sqrt(energy / @as(f64, @floatFromInt(100 * BLOCK_SIZE))), 0.01);
    // And the second LFO is what it was: depth 0.
    try std.testing.expectEqual(@as(f64, 0.0), eng.param_state.read_snapshot().values[132]);
}

test "pitch: a vibrato from the matrix leaves nothing at the block rate beside the tone" {
    // The pitch of a voice was set once per block: a vibrato was a
    // staircase of 344.5 steps a second, and every partial carried
    // sidebands at that distance (model: -50 dB beside a partial at 2 kHz
    // for 50 cents at 6 Hz, -86 dB with a straight line from block to block).
    // Oscillator 1, then oscillator 2 alone: the matrix used to move the first only.
    for ([_]bool{ true, false }) |first| {
        const eng = try sine_test_engine(if (first) 0 else 1);
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.lfo_rate, 6.0);
        eng.param_state.set_param(.lfo_depth, 1.0);
        // Slot 0: LFO 1 (source 0) to the pitch (target 2): a quarter of its 200 cents.
        const slot0 = param.MOD_MATRIX_BASE;
        eng.param_state.set_param(@enumFromInt(slot0), 0.0);
        eng.param_state.set_param(@enumFromInt(slot0 + 1), 2.0);
        eng.param_state.set_param(@enumFromInt(slot0 + 2), 0.25);
        eng.handle_midi_event(&[_]u8{ 0x90, 96, 100 }); // 2093 Hz
        var out_l: [BLOCK_SIZE]f32 = undefined;
        var out_r: [BLOCK_SIZE]f32 = undefined;
        for (0..60) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
        const blocks = 344;
        const recording = try std.testing.allocator.alloc(f32, blocks * BLOCK_SIZE);
        defer std.testing.allocator.free(recording);
        for (0..blocks) |block| {
            eng.process(&out_l, &out_r, BLOCK_SIZE);
            @memcpy(recording[block * BLOCK_SIZE ..][0..BLOCK_SIZE], &out_l);
        }
        // That the pitch moves at all: the tone is spread, less than half of it stays within 10 Hz of the note.
        const windowed = try std.testing.allocator.alloc(f64, recording.len);
        defer std.testing.allocator.free(windowed);
        const n: f64 = @floatFromInt(recording.len);
        for (recording, windowed, 0..) |x, *w, i| w.* = @as(f64, x) * (0.5 - 0.5 * @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / n));
        const tone_hz = 440.0 * std.math.pow(f64, 2.0, (96.0 - 69.0) / 12.0);
        const at_rest = band_energy(windowed, 44100.0, tone_hz - 10.0, tone_hz + 10.0) / band_energy(windowed, 44100.0, tone_hz - 150.0, tone_hz + 150.0);
        const beside_db = try block_rate_sidebands_db(recording, 44100.0, tone_hz, 44100.0 / @as(f64, BLOCK_SIZE));
        std.debug.print("\n[WP-497] vibrato 6 Hz on a sine of 2093 Hz, oscillator {}: {d:.2} of the tone within 10 Hz of the note; at the block rate beside it {d:.1} dB\n", .{ @as(u8, if (first) 1 else 2), at_rest, beside_db });
        try std.testing.expect(at_rest < 0.5);
        try std.testing.expect(beside_db < -75.0);
    }
}

test "pitch: under a vibrato the string stays within 1 dB of the level of one with its length set at every sample" {
    // render_physical_block sets the length every 16 samples and glides the
    // allpass in between. Splitting the loop anew under the allpass's state
    // could add energy at each step. Against it the same struck string (a
    // fixed seed) with its length set at every sample. 1 dB: about the
    // smallest change of loudness that is heard.
    const rate: f32 = 44100.0;
    const hz: f32 = 268.9;
    const settle: usize = 24;
    const blocks: usize = settle + 160;
    var glide = physical_mod.PhysicalEngine.init(.karplus, rate);
    var exact = physical_mod.PhysicalEngine.init(.karplus, rate);
    var ramp: [BLOCK_SIZE]f32 = undefined;
    var out: [BLOCK_SIZE]f32 = undefined;
    var power: [2]f64 = .{ 0.0, 0.0 };
    for (0..blocks) |b| {
        for (&ramp, 0..) |*r, i| {
            const at: f64 = @floatFromInt(b * BLOCK_SIZE + i);
            r.* = @floatCast(std.math.pow(f64, 2.0, 10.0 / 1200.0 * @sin(2.0 * std.math.pi * 5.5 * at / 44100.0)));
        }
        block_engines.render_physical_block(&glide, hz, &ramp, b == 0, 0.0, &out);
        if (b == 0) {
            exact.set_frequency(hz * ramp[0]);
            exact.set_damping(0.9975);
            // Struck and levelled as render_physical_block does it.
            exact.karplus.excite(physical_mod.PLUCK_AMPLITUDE);
        }
        for (out, ramp) |x, r| {
            exact.set_frequency(hz * r);
            const y = exact.process_sample() * physical_mod.PLUCK_LEVEL;
            if (b < settle) continue;
            power[0] += @as(f64, x) * x;
            power[1] += @as(f64, y) * y;
        }
    }
    const n: f64 = @floatFromInt((blocks - settle) * BLOCK_SIZE);
    const db = 10.0 * std.math.log10(power[0] / power[1]);
    std.debug.print("\n    string under a vibrato: {d:.2} dB against its length set at every sample, rms {d:.4}\n", .{ db, @sqrt(power[0] / n) });
    // Both are heard.
    for (power) |sq| try std.testing.expect(@sqrt(sq / n) > 1e-3);
    try std.testing.expect(@abs(db) <= 1.0);
}

test "pitch: at a pitch that stands, the string through a pitch ramp is bit for bit what it is without one" {
    // The glide acts only where the pitch moves: with a ramp that stands at
    // 1 every point of it is the length set.
    const ones = [_]f32{1.0} ** BLOCK_SIZE;
    for ([_]f32{ 65.41, 268.9, 1046.5 }) |hz| {
        var ramped = physical_mod.PhysicalEngine.init(.karplus, 44100.0);
        var plain = physical_mod.PhysicalEngine.init(.karplus, 44100.0);
        var a: [BLOCK_SIZE]f32 = undefined;
        var b: [BLOCK_SIZE]f32 = undefined;
        var peak: f32 = 0.0;
        for (0..40) |block| {
            // Whole blocks and ones cut short, off the glide's steps too.
            const frames: usize = if (block % 3 == 2) 100 else BLOCK_SIZE;
            block_engines.render_physical_block(&ramped, hz, ones[0..frames], block == 0, 0.0, a[0..frames]);
            block_engines.render_physical_block(&plain, hz, null, block == 0, 0.0, b[0..frames]);
            try std.testing.expectEqualSlices(f32, b[0..frames], a[0..frames]);
            for (a[0..frames]) |x| peak = @max(peak, @abs(x));
        }
        // Heard: two silent strings are equal too.
        try std.testing.expect(peak > 1e-3);
    }
}

/// A vibrato on a string: its note, how far to either side and how fast.
const StringBend = struct { hz: f32, cents: f64, rate_hz: f64 };

test "pitch: under a vibrato the string's loop delay glides sample by sample, it makes no step every 16 samples" {
    // The loop's whole delay (whole part, the allpass's phase delay at the
    // fundamental, the half sample of the lowpass) sample by sample, and
    // against it the length set every 16 samples with nothing between. In the
    // string's sound such steps lie under its own floor (near -56 dB), so the
    // delay itself is read. A step is measured against the largest change the
    // vibrato asks of the delay in one sample.
    // A long string moves furthest: its loop goes by up to two samples in 16
    // where the string of 269 Hz goes by 0.06. With the whole part chosen
    // for the start of a step alone, the allpass ran out of room on the way
    // and the next step jumped: 10.7 times at 65 Hz, 14.7 with 200 cents.
    const bends = [_]StringBend{
        .{ .hz = 44100.0 / 16.0 / 10.25, .cents = 50.0, .rate_hz = 5.5 },
        .{ .hz = 44100.0 / 16.0 / 10.25, .cents = 200.0, .rate_hz = 5.5 },
        .{ .hz = 65.41, .cents = 50.0, .rate_hz = 5.5 },
        .{ .hz = 65.41, .cents = 200.0, .rate_hz = 5.5 },
        .{ .hz = 32.7, .cents = 200.0, .rate_hz = 5.5 },
        .{ .hz = 32.7, .cents = 1200.0, .rate_hz = 1.0 },
        .{ .hz = 1046.5, .cents = 50.0, .rate_hz = 5.5 },
    };
    const blocks: usize = 400;
    const n: usize = blocks * BLOCK_SIZE;
    const a = std.testing.allocator;
    const lens = [2][]usize{ try a.alloc(usize, n), try a.alloc(usize, n) };
    defer for (lens) |l| a.free(l);
    const coeffs = [2][]f32{ try a.alloc(f32, n), try a.alloc(f32, n) };
    defer for (coeffs) |c| a.free(c);
    const ideal = try a.alloc(f64, n);
    defer a.free(ideal);
    var good = true;
    for (bends) |bend| {
        var glide = physical_mod.PhysicalEngine.init(.karplus, 44100.0);
        var steps = physical_mod.PhysicalEngine.init(.karplus, 44100.0);
        glide.karplus.tuning.trace = .{ .len = lens[0], .coeff = coeffs[0] };
        steps.karplus.tuning.trace = .{ .len = lens[1], .coeff = coeffs[1] };
        var ramp: [BLOCK_SIZE]f32 = undefined;
        var out: [BLOCK_SIZE]f32 = undefined;
        for (0..blocks) |b| {
            for (&ramp, 0..) |*r, i| {
                const at: f64 = @floatFromInt(b * BLOCK_SIZE + i);
                r.* = @floatCast(std.math.exp2(bend.cents / 1200.0 * @sin(2.0 * std.math.pi * bend.rate_hz * at / 44100.0)));
                ideal[b * BLOCK_SIZE + i] = 44100.0 / (@as(f64, bend.hz) * r.*);
            }
            block_engines.render_physical_block(&glide, bend.hz, &ramp, b == 0, 0.0, &out);
            for (out) |x| try std.testing.expect(@abs(x) < 4.0);
            if (b == 0) {
                steps.set_frequency(bend.hz * ramp[0]);
                steps.set_damping(0.9975);
                steps.karplus.excite(physical_mod.PLUCK_AMPLITUDE);
            }
            for (0..BLOCK_SIZE) |i| {
                if (i % block_engines.PITCH_STEP == 0) steps.set_frequency(bend.hz * ramp[i]);
                _ = steps.process_sample();
            }
        }
        var asked: f64 = 0.0;
        for (BLOCK_SIZE + 1..n) |i| asked = @max(asked, @abs(ideal[i] - ideal[i - 1]));
        var ratio: [2]f64 = undefined;
        var off_cents: [2]f64 = undefined;
        for ([_]*const physical_mod.LoopTrace{ &glide.karplus.tuning.trace.?, &steps.karplus.tuning.trace.? }, &ratio, &off_cents) |trace, *times, *off| {
            try std.testing.expectEqual(n, trace.at);
            var largest: f64 = 0.0;
            off.* = 0.0;
            var before = trace.delay(BLOCK_SIZE, 2.0 * std.math.pi / ideal[BLOCK_SIZE]);
            // From the second block on: the first holds the strike.
            for (BLOCK_SIZE + 1..n) |i| {
                const d = trace.delay(i, 2.0 * std.math.pi / ideal[i]);
                largest = @max(largest, @abs(d - before));
                off.* = @max(off.*, @abs(1200.0 * std.math.log2(d / ideal[i])));
                before = d;
            }
            times.* = largest / asked;
        }
        // The glide: no change in one sample more than twice what the vibrato
        // asks there, within 1 cent of each sample's pitch. The counter-check:
        // the old step every 16 samples.
        const ok = ratio[0] <= 2.0 and off_cents[0] <= 1.0 and ratio[1] >= 8.0;
        good = good and ok;
        std.debug.print("\n[string glide] {d:.2} Hz, +-{d:.0} cents at {d:.1} Hz: the loop delay changes in one sample by at most {d:.2} times what the vibrato asks ({d:.4} samples), {d:.2} cents off at most; set every 16 samples {d:.2} times, {d:.2} cents: {s}\n", .{ bend.hz, bend.cents, bend.rate_hz, ratio[0], asked, off_cents[0], ratio[1], off_cents[1], if (ok) "ok" else "WRONG" });
    }
    try std.testing.expect(good);
}

/// What plays in the vibrato test below besides the sine: each of these takes the pitch of the voice on a way of its own.
const PitchedSource = struct {
    name: []const u8,
    /// What an oscillator plays, or null: the sub alone.
    engine: ?u8,
    /// The key at which its fundamental is 2093 Hz.
    key: u8,
};

test "pitch: a vibrato leaves nothing at the block rate beside the tone of the wavetable, FM, the sub and the formant voice" {
    // Each of them took its pitch once per block after the oscillators had
    // stopped doing so: the same staircase, 344.5 steps a second. With it the
    // formant voice is at -44 dB and the others at -50; as they are, -78.6 and
    // -85.4, the sine's own. (The string is gone by the time this listens.)
    const sources = [_]PitchedSource{
        .{ .name = "wavetable", .engine = param.OSC_ENGINE_WAVETABLE, .key = 96 },
        .{ .name = "FM", .engine = param.OSC_ENGINE_FM, .key = 96 },
        // An octave under its key.
        .{ .name = "sub", .engine = null, .key = 108 },
        .{ .name = "formant", .engine = param.OSC_ENGINE_FORMANT, .key = 96 },
    };
    const tone_hz = 440.0 * std.math.pow(f64, 2.0, (96.0 - 69.0) / 12.0);
    const blocks = 344;
    const recording = try std.testing.allocator.alloc(f32, blocks * BLOCK_SIZE);
    defer std.testing.allocator.free(recording);
    const windowed = try std.testing.allocator.alloc(f64, recording.len);
    defer std.testing.allocator.free(windowed);
    var held = true;
    // Each of the three oscillators has a line of its own for them; the sub is one.
    for (sources) |source| for (0..if (source.engine == null) 1 else 3) |osc| {
        const eng = try sine_test_engine(if (source.engine == null) 3 else osc);
        defer destroy_test_engine(eng);
        const plays = [_]param.ParamID{ .osc1_engine, .osc2_engine, .osc3_engine };
        if (source.engine) |engine| eng.param_state.set_param(plays[osc], @floatFromInt(engine));
        eng.wt_factory = try engine_zig.shared_wavetables.factory();
        for (&eng.parts) |*part| part.wt_engine = eng.wt_factory.?;
        eng.param_state.set_param(.lfo_rate, 6.0);
        eng.param_state.set_param(.lfo_depth, 1.0);
        // Slot 0: LFO 1 (source 0) to the pitch (target 2): a quarter of its 200 cents.
        const slot0 = param.MOD_MATRIX_BASE;
        eng.param_state.set_param(@enumFromInt(slot0), 0.0);
        eng.param_state.set_param(@enumFromInt(slot0 + 1), 2.0);
        eng.param_state.set_param(@enumFromInt(slot0 + 2), 0.25);
        eng.handle_midi_event(&[_]u8{ 0x90, source.key, 100 });
        var out_l: [BLOCK_SIZE]f32 = undefined;
        var out_r: [BLOCK_SIZE]f32 = undefined;
        for (0..60) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (0..blocks) |block| {
            eng.process(&out_l, &out_r, BLOCK_SIZE);
            @memcpy(recording[block * BLOCK_SIZE ..][0..BLOCK_SIZE], &out_l);
        }
        const n: f64 = @floatFromInt(recording.len);
        for (recording, windowed, 0..) |x, *w, i| w.* = @as(f64, x) * (0.5 - 0.5 * @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / n));
        const around = band_energy(windowed, 44100.0, tone_hz - 150.0, tone_hz + 150.0);
        // That there is a tone, and that its pitch moves.
        const at_rest = band_energy(windowed, 44100.0, tone_hz - 10.0, tone_hz + 10.0) / around;
        const beside_db = try block_rate_sidebands_db(recording, 44100.0, tone_hz, 44100.0 / @as(f64, BLOCK_SIZE));
        const good = around > 1.0 and at_rest < 0.5 and beside_db < -75.0;
        std.debug.print("\n  vibrato 6 Hz at 2093 Hz, {s}, oscillator {d}: energy {d:.1}, {d:.2} of the tone within 10 Hz of the note; at the block rate beside it {d:.1} dB: {s}\n", .{ source.name, osc + 1, around, at_rest, beside_db, if (good) "ok" else "WRONG" });
        held = held and good;
    };
    try std.testing.expect(held);
}

/// The pitch of a steady tone from its upward zero crossings, each placed between two samples.
fn pitch_to_the_cent(samples: []const f32, sample_rate: f64) f64 {
    var first: ?f64 = null;
    var last: f64 = 0.0;
    var periods: f64 = 0.0;
    for (samples[0 .. samples.len - 1], samples[1..], 0..) |a, b, i| {
        if (a <= 0.0 and b > 0.0) {
            const at = @as(f64, @floatFromInt(i)) + @as(f64, -a) / (@as(f64, b) - @as(f64, a));
            if (first == null) first = at else periods += 1.0;
            last = at;
        }
    }
    const from = first orelse return 0.0;
    if (periods < 1.0) return 0.0;
    return periods * sample_rate / (last - from);
}

/// Render `blocks` blocks and return the pitch of the last `measured` of them.
fn render_pitch(eng: *Engine, blocks: usize, measured: usize) !f64 {
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    const recording = try std.testing.allocator.alloc(f32, measured * BLOCK_SIZE);
    defer std.testing.allocator.free(recording);
    for (0..blocks) |block| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        if (block >= blocks - measured) @memcpy(recording[(block - (blocks - measured)) * BLOCK_SIZE ..][0..BLOCK_SIZE], &out_l);
    }
    return pitch_to_the_cent(recording, 44100.0);
}

fn cents_between(from_hz: f64, to_hz: f64) f64 {
    return 1200.0 * std.math.log2(to_hz / from_hz);
}

test "pitch wheel: it bends every oscillator and the sub by its range, to the cent" {
    // MIDI pitch bend was thrown away; the wheel of the UI wrote into the
    // phase mode of oscillator 1.
    const names = [_][]const u8{ "oscillator 1", "oscillator 2", "oscillator 3", "the sub" };
    for (names, 0..) |name, which| {
        const eng = try sine_test_engine(which);
        defer destroy_test_engine(eng);
        eng.handle_midi_event(&[_]u8{ 0x90, 72, 100 });
        const rest = try render_pitch(eng, 260, 200);
        // All the way up, with the range as it comes: two semitones.
        eng.handle_midi_event(&[_]u8{ 0xE0, 0x7F, 0x7F });
        const up = cents_between(rest, try render_pitch(eng, 260, 200));
        // A range of an octave.
        eng.param_state.set_param(.pitch_bend_range, 12.0);
        const octave_up = cents_between(rest, try render_pitch(eng, 260, 200));
        // All the way down.
        eng.handle_midi_event(&[_]u8{ 0xE0, 0x00, 0x00 });
        const octave_down = cents_between(rest, try render_pitch(eng, 260, 200));
        // Half-way up and back to the middle.
        eng.handle_midi_event(&[_]u8{ 0xE0, 0x00, 0x60 });
        const half_up = cents_between(rest, try render_pitch(eng, 260, 200));
        eng.handle_midi_event(&[_]u8{ 0xE0, 0x00, 0x40 });
        const middle = cents_between(rest, try render_pitch(eng, 260, 200));
        std.debug.print("\n[WP-497] pitch wheel, {s} at {d:.2} Hz: up {d:.3} cents, with a range of 12: up {d:.3}, down {d:.3}, half up {d:.3}, middle {d:.3}\n", .{ name, rest, up, octave_up, octave_down, half_up, middle });
        try std.testing.expectApproxEqAbs(@as(f64, 200.0), up, 0.5);
        try std.testing.expectApproxEqAbs(@as(f64, 1200.0), octave_up, 0.5);
        try std.testing.expectApproxEqAbs(@as(f64, -1200.0), octave_down, 0.5);
        try std.testing.expectApproxEqAbs(1200.0 * 4096.0 / 8191.0, half_up, 0.5);
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), middle, 0.5);
    }
}

test "pitch wheel: a step of the wheel arrives as a glide" {
    // A wheel that sends 7 bits jumps by 3 cents at a range of two
    // semitones; a hand that is fast makes it eight of them at once.
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.handle_midi_event(&[_]u8{ 0x90, 72, 100 });
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for (0..60) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    const blocks = 64;
    const recording = try std.testing.allocator.alloc(f32, blocks * BLOCK_SIZE);
    defer std.testing.allocator.free(recording);
    for (0..blocks) |block| {
        // Every eighth block the wheel is eight of its 64 upper steps further: 25 cents.
        if (block % 8 == 0) eng.handle_midi_event(&[_]u8{ 0xE0, 0x00, @intCast(0x40 + 8 * (block / 8 + 1) - 1) });
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        @memcpy(recording[block * BLOCK_SIZE ..][0..BLOCK_SIZE], &out_l);
    }
    // The pitch of every period, and the largest change from one to the next.
    var last_at: ?f64 = null;
    var last_cents: ?f64 = null;
    var largest_change: f64 = 0.0;
    var lowest_change: f64 = 100.0;
    var periods: usize = 0;
    for (recording[0 .. recording.len - 1], recording[1..], 0..) |a, b, i| {
        if (!(a <= 0.0 and b > 0.0)) continue;
        const at = @as(f64, @floatFromInt(i)) + @as(f64, -a) / (@as(f64, b) - @as(f64, a));
        if (last_at) |before| {
            const cents = 1200.0 * std.math.log2((44100.0 / (at - before)) / 523.2511);
            if (last_cents) |previous| {
                largest_change = @max(largest_change, cents - previous);
                lowest_change = @min(lowest_change, cents - previous);
            }
            last_cents = cents;
            periods += 1;
        }
        last_at = at;
    }
    std.debug.print("\n[WP-497] wheel in steps of 25 cents: over {} periods the pitch rises to {d:.1} cents, by {d:.2} cents at most from one period to the next (and by {d:.2} at least)\n", .{ periods, last_cents.?, largest_change, lowest_change });
    try std.testing.expect(last_cents.? > 190.0);
    // A jump would be 25 cents in one period. Gliding with 5 ms, the most is
    // 25 * (1 - exp(-1.9 / 5)) = 8 cents in a period of 1.9 ms.
    try std.testing.expect(largest_change < 10.0);
    // And it never goes back.
    try std.testing.expect(lowest_change > -0.05);
}

/// Run `blocks` blocks and return the cycles of the second LFO: how many, the shortest and the longest (in blocks), and its lowest value.
fn second_lfo_cycles(eng: *Engine, blocks: usize) struct { count: usize, shortest: usize, longest: usize, lowest: f32 } {
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var count: usize = 0;
    var shortest: usize = blocks;
    var longest: usize = 0;
    var lowest: f32 = 1.0;
    var last_value: f32 = 0.0;
    var last_rise: ?usize = null;
    var middle: f32 = 0.0;
    // Unipolar, the LFO swings around a half.
    for (0..blocks) |block| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        const value = eng.part_at(0).lfo_values[1];
        lowest = @min(lowest, value);
        if (block == 0) middle = if (eng.param_state.read_snapshot().values[@intFromEnum(param.ParamID.lfo2_polarity)] >= 0.5) 0.5 else 0.0;
        if (block > 0 and last_value <= middle and value > middle) {
            if (last_rise) |before| {
                count += 1;
                shortest = @min(shortest, block - before);
                longest = @max(longest, block - before);
            }
            last_rise = block;
        }
        last_value = value;
    }
    return .{ .count = count, .shortest = shortest, .longest = longest, .lowest = lowest };
}

test "second LFO: it keeps its rate, follows the tempo when synced, can be unipolar, and the bus lets the first move it" {
    // It had waveform, rate and depth only, and the first LFO moved its rate
    // by up to half at all times.
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.lfo_rate, 1.0);
    eng.param_state.set_param(.lfo_depth, 1.0);
    eng.param_state.set_param(.lfo2_rate, 4.0);
    eng.param_state.set_param(.lfo2_depth, 1.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    const second = 345; // blocks of 128 samples in a second at 44.1 kHz, about
    _ = second_lfo_cycles(eng, 20);

    // Its own rate, whatever the first LFO does: 4 Hz, every cycle 86 blocks.
    const free = second_lfo_cycles(eng, 4 * second);
    try std.testing.expect(free.count >= 15 and free.count <= 16);
    try std.testing.expect(free.longest - free.shortest <= 2);
    try std.testing.expect(free.lowest < -0.9);

    // The bus on: the first LFO stretches and squeezes its cycles.
    eng.param_state.set_param(.lfo_bus, 1.0);
    const bussed = second_lfo_cycles(eng, 4 * second);
    try std.testing.expect(bussed.longest > bussed.shortest + bussed.shortest / 3);
    eng.param_state.set_param(.lfo_bus, 0.0);

    // Synced to the tempo: 120 BPM is 2 Hz.
    eng.param_state.set_param(.lfo2_sync, 1.0);
    const synced = second_lfo_cycles(eng, 4 * second);
    try std.testing.expect(synced.count >= 7 and synced.count <= 8);
    eng.param_state.set_param(.lfo2_sync, 0.0);

    // Unipolar: it never goes below nothing.
    eng.param_state.set_param(.lfo2_polarity, 1.0);
    const unipolar = second_lfo_cycles(eng, 2 * second);
    try std.testing.expect(unipolar.lowest > -0.01);
    try std.testing.expect(unipolar.count >= 7);

    std.debug.print("\n[WP-497] second LFO at 4 Hz: {} cycles in 4 s, {} to {} blocks each; with the bus {} to {} blocks; synced at 120 BPM {} cycles; unipolar lowest {d:.3}\n", .{ free.count, free.shortest, free.longest, bussed.shortest, bussed.longest, synced.count, unipolar.lowest });
}

/// The level of `count` blocks, as a root mean square.
fn level_of_blocks(eng: *Engine, count: usize) f64 {
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var energy: f64 = 0.0;
    for (0..count) |_| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (out_l) |value| energy += @as(f64, value) * value;
    }
    return @sqrt(energy / @as(f64, @floatFromInt(count * BLOCK_SIZE)));
}

test "mod recorder: a gesture plays into Macro 1, once or in a loop, with the tempo, from a key, and gives the macro back" {
    // The REC button of the UI recorded "the last parameter" into a drawing
    // and announced it on a number that is a band of the EQ.
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.master_volume, 0.2);
    // Macro 1 takes the level down: at 1 it is 0.2 of what it is at 0.
    const slot0 = param.MOD_MATRIX_BASE;
    eng.param_state.set_param(@enumFromInt(slot0), 6.0);
    eng.param_state.set_param(@enumFromInt(slot0 + 1), 3.0);
    eng.param_state.set_param(@enumFromInt(slot0 + 2), -0.8);
    // The gesture: Macro 1 from 0 to 1 in a straight line, one second long.
    set_gesture(eng, &.{ .{ 0.0, 0.0, 0.0 }, .{ 1.0, 1.0, 0.0 } });
    eng.param_state.set_param(.rec_length, 1.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 100 });
    _ = level_of_blocks(eng, 100);
    const rest = level_of_blocks(eng, 40);
    const tenth = 34; // blocks of 128 samples in 0.1 s, about

    // Once: a tenth of a second in the level has hardly moved, eight tenths
    // in it is near the bottom, afterwards the end is held.
    eng.param_state.set_param(.rec_play, 1.0);
    _ = level_of_blocks(eng, tenth / 2);
    const early = level_of_blocks(eng, tenth) / rest;
    _ = level_of_blocks(eng, 6 * tenth + tenth / 2);
    const late = level_of_blocks(eng, tenth) / rest;
    _ = level_of_blocks(eng, 4 * tenth);
    const held = level_of_blocks(eng, tenth) / rest;
    try std.testing.expectApproxEqAbs(@as(f64, 1.0 - 0.8 * 0.1), early, 0.05);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0 - 0.8 * 0.8), late, 0.06);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), held, 0.02);

    // A key, with "key start": the gesture begins again.
    eng.param_state.set_param(.rec_trigger, 1.0);
    _ = level_of_blocks(eng, 4);
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 100 });
    _ = level_of_blocks(eng, tenth / 2);
    const from_key = level_of_blocks(eng, tenth) / rest;
    try std.testing.expectApproxEqAbs(early, from_key, 0.06);
    eng.param_state.set_param(.rec_trigger, 0.0);

    // Stopped, the macro is its knob again.
    eng.param_state.set_param(.rec_play, 0.0);
    _ = level_of_blocks(eng, 40);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), level_of_blocks(eng, 40) / rest, 0.02);

    // In a loop the gesture comes round: early in the second round it is where it was early in the first.
    eng.param_state.set_param(.rec_loop, 1.0);
    eng.param_state.set_param(.rec_play, 1.0);
    _ = level_of_blocks(eng, 345 + tenth / 2);
    const again = level_of_blocks(eng, tenth) / rest;
    try std.testing.expectApproxEqAbs(early, again, 0.06);
    eng.param_state.set_param(.rec_play, 0.0);
    _ = level_of_blocks(eng, 8);

    // With the tempo: two beats. At 120 that is the second it was recorded
    // in; at 240 it is half a second, and a quarter of a second in the
    // gesture is half way.
    eng.param_state.set_param(.rec_loop, 0.0);
    eng.param_state.set_param(.rec_beats, 2.0);
    eng.param_state.set_param(.tempo, 240.0);
    eng.param_state.set_param(.rec_play, 1.0);
    _ = level_of_blocks(eng, 2 * tenth);
    const half_way = level_of_blocks(eng, tenth) / rest; // 0.2 to 0.3 s of 0.5 s
    _ = level_of_blocks(eng, 4 * tenth);
    const ended = level_of_blocks(eng, tenth) / rest;
    try std.testing.expectApproxEqAbs(@as(f64, 1.0 - 0.8 * 0.5), half_way, 0.06);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), ended, 0.02);

    std.debug.print("\n[WP-497] mod recorder, Macro 1 from 0 to 1 in a second on the level: {d:.3} early, {d:.3} late, {d:.3} held; from a key {d:.3}; second round of the loop {d:.3}; two beats at 240 BPM: {d:.3} half way, {d:.3} at the end\n", .{ early, late, held, from_key, again, half_way, ended });
}

test "mod recorder: the way back to the beginning of a loop does not click" {
    // Macro 1 from 0 to 1 on the level of a sine, looped: without the seam
    // the level would jump from 0.2 to 1 within a block, once a second.
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.master_volume, 0.2);
    const slot0 = param.MOD_MATRIX_BASE;
    eng.param_state.set_param(@enumFromInt(slot0), 6.0);
    eng.param_state.set_param(@enumFromInt(slot0 + 1), 3.0);
    eng.param_state.set_param(@enumFromInt(slot0 + 2), -0.8);
    set_gesture(eng, &.{ .{ 0.0, 0.0, 0.0 }, .{ 1.0, 1.0, 0.0 } });
    eng.param_state.set_param(.rec_length, 0.5);
    eng.param_state.set_param(.rec_loop, 1.0);
    // 1760 Hz: five cycles in a block, so the level of a single block is steady to a hundredth.
    eng.handle_midi_event(&[_]u8{ 0x90, 93, 100 });
    _ = level_of_blocks(eng, 100);
    const rest = level_of_blocks(eng, 40);
    try std.testing.expectEqual(@as(f32, -1.0), @as(f32, @bitCast(eng.rec_phase_shown.load(.acquire))));
    eng.param_state.set_param(.rec_play, 1.0);
    var before = level_of_blocks(eng, 1) / rest;
    var largest_step: f64 = 0.0;
    var lowest: f64 = 1.0;
    var highest: f64 = 0.0;
    for (0..4 * 345) |_| {
        const now = level_of_blocks(eng, 1) / rest;
        largest_step = @max(largest_step, @abs(now - before));
        lowest = @min(lowest, now);
        highest = @max(highest, now);
        before = now;
    }
    std.debug.print("\n[WP-497] mod recorder, ramp on the level looped twice a second: level {d:.3} to {d:.3}, largest step from block to block {d:.3} of the full level\n", .{ lowest, highest, largest_step });
    // The whole swing is played.
    try std.testing.expect(lowest < 0.25 and highest > 0.95);
    // The way back takes its 30 ms: at its steepest pi/2 * 0.8 * block / 30 ms = 0.122 of the level in a block (a jump would be 0.8).
    try std.testing.expect(largest_step < 0.15);
    // The UI is told where the gesture stands.
    const shown: f32 = @bitCast(eng.rec_phase_shown.load(.acquire));
    try std.testing.expect(shown >= 0.0 and shown < 1.0);
}

test "mod recorder: with the arpeggiator on a key starts the gesture, the notes of the arpeggiator do not; and a stop leads the macro back" {
    // "Key start" hung on every note that reached the voices: with the
    // arpeggiator on, each of its steps started the gesture again, and the
    // key itself did not.
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.master_volume, 0.2);
    eng.param_state.set_param(.arp_on, 1.0);
    set_gesture(eng, &.{ .{ 0.0, 0.0, 0.0 }, .{ 1.0, 1.0, 0.0 } });
    eng.param_state.set_param(.rec_length, 1.0);
    eng.param_state.set_param(.rec_trigger, 1.0);
    eng.param_state.set_param(.rec_play, 1.0);
    _ = level_of_blocks(eng, 4);
    try std.testing.expect(eng.part_at(0).recorder.playing);
    // A key: the gesture starts with it. Eight tenths of a second of
    // arpeggio later it is eight tenths through.
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    _ = level_of_blocks(eng, 276);
    try std.testing.expectApproxEqAbs(@as(f64, 0.8), eng.part_at(0).recorder.phase, 0.03);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), eng.part_at(0).rec_values.?[0], 0.03);
    // A second key starts it again.
    eng.handle_midi_event(&[_]u8{ 0x90, 64, 100 });
    _ = level_of_blocks(eng, 34);
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), eng.part_at(0).recorder.phase, 0.02);

    // Stopped with the knob at nothing: the macro is led there, it does not drop.
    eng.param_state.set_param(.arp_on, 0.0);
    eng.param_state.set_param(.rec_play, 0.0);
    var before: f32 = eng.part_at(0).rec_values.?[0];
    var largest: f32 = 0.0;
    var led: usize = 0;
    for (0..30) |_| {
        _ = level_of_blocks(eng, 1);
        const now: f32 = if (eng.part_at(0).rec_values) |values| values[0] else 0.0;
        if (eng.part_at(0).rec_values != null) led += 1;
        largest = @max(largest, @abs(now - before));
        before = now;
    }
    try std.testing.expectEqual(@as(?[2]f32, null), eng.part_at(0).rec_values);
    try std.testing.expect(led >= 8 and led <= 12); // 30 ms of blocks of 2.9 ms
    try std.testing.expect(largest < 0.03);
    // The UI is told that nothing plays.
    try std.testing.expectEqual(@as(f32, -1.0), @as(f32, @bitCast(eng.rec_phase_shown.load(.acquire))));
}

test "tempo: a tempo of the host reaches a synced LFO while the engine is at rest" {
    // At rest the LFOs were set up anew only when a parameter said so; the
    // tempo of a host is no parameter.
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.lfo_sync, 1.0);
    eng.param_state.set_param(.lfo_depth, 1.0);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for (0..40) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expect(eng.last_block_idle);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), eng.part_at(0).lfo_pool.lfos[0].rate, 1e-4);
    eng.set_host_tempo(60.0);
    for (0..4) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expect(eng.last_block_idle);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), eng.part_at(0).lfo_pool.lfos[0].rate, 1e-4);
    try std.testing.expectEqual(@as(f32, -60.0), @as(f32, @bitCast(eng.tempo_shown.load(.acquire))));
    eng.set_host_tempo(0.0);
    for (0..4) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), eng.part_at(0).lfo_pool.lfos[0].rate, 1e-4);
    try std.testing.expectEqual(@as(f32, 120.0), @as(f32, @bitCast(eng.tempo_shown.load(.acquire))));
}

test "tempo: the parameter sets it, a host overrules it, and what runs with it follows" {
    // Nothing set the tempo of the engine: it ran at 120 whatever was asked.
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.lfo2_rate, 4.0);
    eng.param_state.set_param(.lfo2_depth, 1.0);
    eng.param_state.set_param(.lfo2_sync, 1.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    const second = 345;
    _ = second_lfo_cycles(eng, 20);
    try std.testing.expectEqual(@as(f32, 120.0), eng.bpm);

    // 90 beats a minute: a synced LFO makes 1.5 cycles a second, 6 in 4 s.
    eng.param_state.set_param(.tempo, 90.0);
    const at_90 = second_lfo_cycles(eng, 4 * second);
    try std.testing.expectEqual(@as(f32, 90.0), eng.bpm);
    try std.testing.expect(at_90.count >= 5 and at_90.count <= 6);
    // The delay is off and at rest: it sets no controls (#531) and takes the
    // tempo in the block that wakes it, before it runs.
    try std.testing.expect(eng.part_at(0).delay_stereo.bpm != 90.0);
    eng.param_state.set_param(.fx_delay_mix, 0.5);
    _ = second_lfo_cycles(eng, 1);
    try std.testing.expectEqual(@as(f32, 90.0), eng.part_at(0).delay_stereo.bpm);

    // The host says 150: 2.5 cycles a second, whatever the parameter says.
    eng.set_host_tempo(150.0);
    const at_150 = second_lfo_cycles(eng, 4 * second);
    try std.testing.expectEqual(@as(f32, 150.0), eng.bpm);
    try std.testing.expect(at_150.count >= 9 and at_150.count <= 10);

    // The host gives none any more: the parameter again. Out of range it is held, and what is no number changes nothing.
    eng.set_host_tempo(0.0);
    _ = second_lfo_cycles(eng, 2);
    try std.testing.expectEqual(@as(f32, 90.0), eng.bpm);
    eng.param_state.set_param(.tempo, 5000.0);
    _ = second_lfo_cycles(eng, 2);
    try std.testing.expectEqual(@as(f32, 300.0), eng.bpm);
    eng.param_state.set_param(.tempo, std.math.nan(f64));
    _ = second_lfo_cycles(eng, 2);
    try std.testing.expectEqual(@as(f32, 300.0), eng.bpm);
    eng.set_host_tempo(std.math.nan(f64));
    try std.testing.expectEqual(@as(f32, 0.0), eng.host_bpm);

    std.debug.print("\n[WP-497] tempo: a synced LFO makes {} cycles in 4 s at 90 BPM, {} at 150 BPM from the host\n", .{ at_90.count, at_150.count });
}

test "matrix: the cutoff it moves goes there sample by sample, not a step a block (#532)" {
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.filter_cutoff, 1000.0);
    // Slot 0: the wheel (source 14) to the cutoff (target 0).
    const slot0 = param.MOD_MATRIX_BASE;
    eng.param_state.set_param(@enumFromInt(slot0), 14.0);
    eng.param_state.set_param(@enumFromInt(slot0 + 1), 0.0);
    eng.param_state.set_param(@enumFromInt(slot0 + 2), 1.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 100 });
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for (0..50) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    const buf = &eng.part_at(0).part_block.cutoff_buf;
    var last = std.math.log2(buf[BLOCK_SIZE - 1]);
    eng.handle_midi_event(&[_]u8{ 0xB0, 1, 127 });
    var moved: f32 = 0.0;
    var largest: f32 = 0.0;
    for (0..20) |_| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (buf) |hz| {
            const now = std.math.log2(hz);
            largest = @max(largest, @abs(now - last));
            moved += @abs(now - last);
            last = now;
        }
    }
    std.debug.print("\n[#532] wheel to the cutoff through the matrix: moved {d:.3} octaves, the largest step from one sample to the next {d:.5}", .{ moved, largest });
    try std.testing.expect(moved > 0.1);
    // A step a block put the move of each block on one sample.
    try std.testing.expect(largest < 0.02 * moved);
}

test "matrix: the cutoff's ramp sounds as computed sample by sample (#532)" {
    // The ramp steps the prewarped frequency by a factor a sample instead of
    // a tan() each; against the engine that computes every sample, through
    // the SVF and the ladder (the two that take these coefficients).
    for ([_]f64{ 0.0, 1.0 }) |filter_type| {
        var outs: [2][40 * BLOCK_SIZE]f32 = undefined;
        for (&outs, [_]bool{ false, true }) |*out, exact| {
            const eng = try sine_test_engine(0);
            defer destroy_test_engine(eng);
            eng.force_per_sample_filter_params = exact;
            eng.param_state.set_param(.osc1_engine, 1.0); // saw: the cutoff is heard
            eng.param_state.set_param(.filter_bypass, 0.0); // sine_test_engine bypasses it
            eng.param_state.set_param(.filter_type, filter_type);
            eng.param_state.set_param(.filter_keytrack, 0.0);
            eng.param_state.set_param(.filter_cutoff, 800.0);
            eng.param_state.set_param(.filter_resonance, 0.6);
            const slot0 = param.MOD_MATRIX_BASE;
            eng.param_state.set_param(@enumFromInt(slot0), 14.0);
            eng.param_state.set_param(@enumFromInt(slot0 + 1), 0.0);
            eng.param_state.set_param(@enumFromInt(slot0 + 2), 1.0);
            eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
            var out_r: [BLOCK_SIZE]f32 = undefined;
            for (0..20) |_| eng.process(out[0..BLOCK_SIZE], &out_r, BLOCK_SIZE);
            eng.handle_midi_event(&[_]u8{ 0xB0, 1, 127 });
            for (0..40) |b| eng.process(out[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &out_r, BLOCK_SIZE);
        }
        var peak: f32 = 0.0;
        var off: f32 = 0.0;
        var unlike: usize = 0;
        for (outs[0], outs[1]) |ramp, exact| {
            peak = @max(peak, @abs(exact));
            off = @max(off, @abs(ramp - exact));
            if (ramp != exact) unlike += 1;
        }
        std.debug.print("\n[#532] filter type {d}: the ramp against every sample computed: off by {d:.1} dB of the peak {d:.3} at most, {d} samples unlike", .{ filter_type, 20.0 * std.math.log10(off / peak + 1e-12), peak, unlike });
        try std.testing.expect(peak > 0.05);
        // The two ways differ (or the ramp was not taken), by little.
        try std.testing.expect(unlike > 0);
        try std.testing.expect(off < 1e-4 * peak);
    }
}

test "modulation wheel: it is a source of the matrix, adds nothing at rest, and takes a fine part" {
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.master_volume, 0.2);
    // Slot 0: the wheel (source 14) to the level (target 3), down by four fifths.
    const slot0 = param.MOD_MATRIX_BASE;
    eng.param_state.set_param(@enumFromInt(slot0), 14.0);
    eng.param_state.set_param(@enumFromInt(slot0 + 1), 3.0);
    eng.param_state.set_param(@enumFromInt(slot0 + 2), -0.8);
    eng.handle_midi_event(&[_]u8{ 0x90, 69, 100 });
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    const Wheel = struct { coarse: ?u8, fine: ?u8, at: f64 };
    const settings = [_]Wheel{
        .{ .coarse = null, .fine = null, .at = 0.0 },
        .{ .coarse = 127, .fine = null, .at = 1.0 }, // a controller without a fine part is at the top
        .{ .coarse = 64, .fine = null, .at = 64.0 / 127.0 },
        .{ .coarse = 64, .fine = 0, .at = 8192.0 / 16383.0 }, // with a fine part: 14 bits
        .{ .coarse = 0, .fine = null, .at = 0.0 },
    };
    var level: [settings.len]f64 = undefined;
    for (settings, &level) |wheel, *measured| {
        if (wheel.coarse) |value| eng.handle_midi_event(&[_]u8{ 0xB0, 1, value });
        if (wheel.fine) |value| eng.handle_midi_event(&[_]u8{ 0xB0, 33, value });
        for (0..200) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
        var energy: f64 = 0.0;
        for (0..100) |_| {
            eng.process(&out_l, &out_r, BLOCK_SIZE);
            for (out_l) |value| energy += @as(f64, value) * value;
        }
        measured.* = @sqrt(energy / @as(f64, @floatFromInt(100 * BLOCK_SIZE)));
    }
    std.debug.print("\n[WP-497] modulation wheel to the level with -1: level {d:.4} at rest, {d:.4} at the top, {d:.4} at 64, {d:.4} at 64 with a fine part, {d:.4} back at rest\n", .{ level[0], level[1], level[2], level[3], level[4] });
    // The oscillator level goes from 1 to 0.2 (the matrix moves it by 0.8 at most), linearly with the wheel.
    for (settings, level) |wheel, measured| try std.testing.expectApproxEqRel(1.0 - 0.8 * wheel.at, measured / level[0], 0.02);
}

test "envelope: a release shortened under a sounding note is the release of that note (#532)" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.env_attack, 0.001);
    eng.param_state.set_param(.env_sustain, 1.0);
    eng.param_state.set_param(.env_release, 5.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    var output_buses: OutputBuses = .{};
    for (0..20) |_| eng.process_multi(&output_buses, BLOCK_SIZE);
    // Shortened while the note sounds, then let go.
    eng.param_state.set_param(.env_release, 0.01);
    eng.process_multi(&output_buses, BLOCK_SIZE);
    eng.handle_midi_event(&[_]u8{ 0x80, 60, 0 });
    // 100 ms on: ten times the release, 50 dB down and more. With the
    // release of the note's start (5 s) it is 1 dB down.
    for (0..35) |_| eng.process_multi(&output_buses, BLOCK_SIZE);
    var peak: f32 = 0.0;
    for (output_buses.buses[0][0]) |x| peak = @max(peak, @abs(x));
    try std.testing.expect(peak < 1e-3);
}

test "envelope: a key struck again in the block it is let go starts without a click (#532)" {
    // The case 4-RapidRetrig of the suite lfo_env: ten notes of 30 ms on
    // one key, attack and release 1 ms, a sine. Over the LAN the note-off
    // and the next note-on come in the same block (#532, 10.4 % of the peak
    // from one sample to the next; sent on the appliance 5.2 %).
    for ([_]usize{ 0, 1 }) |gap_blocks| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, 0.0); // sine
        eng.param_state.set_param(.env_attack, 0.001);
        eng.param_state.set_param(.env_decay, 0.1);
        eng.param_state.set_param(.env_sustain, 1.0);
        eng.param_state.set_param(.env_release, 0.001);
        var output_buses: OutputBuses = .{};
        var prev: f32 = 0.0;
        var peak: f32 = 0.0;
        var step: f32 = 0.0;
        const watch = struct {
            fn block(buses: *const OutputBuses, p: *f32, pk: *f32, st: *f32) void {
                for (buses.buses[0][0]) |x| {
                    pk.* = @max(pk.*, @abs(x));
                    st.* = @max(st.*, @abs(x - p.*));
                    p.* = x;
                }
            }
        }.block;
        for (0..10) |_| {
            eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
            // 30 ms: eleven blocks of 128 at 48 kHz.
            for (0..11) |_| {
                eng.process_multi(&output_buses, BLOCK_SIZE);
                watch(&output_buses, &prev, &peak, &step);
            }
            eng.handle_midi_event(&[_]u8{ 0x80, 60, 0 });
            for (0..gap_blocks) |_| {
                eng.process_multi(&output_buses, BLOCK_SIZE);
                watch(&output_buses, &prev, &peak, &step);
            }
        }
        std.debug.print("\n[#532] retrigger {d} block(s) after the note-off: largest step {d:.1} % of the peak {d:.3}", .{ gap_blocks, 100.0 * step / peak, peak });
        // A sine of 261.6 Hz steps 3.4 % of its peak at most, a fade of 1 ms
        // 2.1 %: together 5.5 %.
        try std.testing.expect(step < 0.065 * peak);
    }
}

/// A thousand values the first two LFOs of every layer draw, from where the
/// engine has them at the start of a note. Played on at 1 kHz, each by
/// itself: at the 20 Hz the engine's rate ends at they would take 50 s.
const RandomTake = struct {
    values: [4][2][1000]f64 = undefined,

    fn fill(self: *RandomTake, eng: *Engine) !void {
        var out_l: [BLOCK_SIZE]f32 = undefined;
        var out_r: [BLOCK_SIZE]f32 = undefined;
        // The layers are on from the first block: a key before it plays in
        // layer A alone, and the LFOs of the others wait for their first note.
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (0..4) |layer| {
            const part = eng.part_at(layer);
            try std.testing.expect(!part.motion_waits);
            for (0..2) |k| {
                var lfo = part.lfo_pool.lfos[k];
                try std.testing.expectEqual(lfo_mod.Waveform.sample_and_hold, lfo.waveform);
                lfo.rate = 1000.0;
                var n: usize = 0;
                var last: f32 = 0.0;
                // A thousand values take a second; twice that is enough.
                for (0..2 * 44100) |_| {
                    const v = lfo.process_sample(44100.0);
                    // Each value held once: two draws in a row are never equal.
                    if (v == last) continue;
                    last = v;
                    self.values[layer][k][n] = v;
                    n += 1;
                    if (n == 1000) break;
                }
                try std.testing.expectEqual(@as(usize, 1000), n);
            }
        }
    }
};

fn correlation(a: []const f64, b: []const f64) f64 {
    const n: f64 = @floatFromInt(a.len);
    var mean: [2]f64 = .{ 0.0, 0.0 };
    for (a, b) |x, y| mean = .{ mean[0] + x / n, mean[1] + y / n };
    var both: f64 = 0.0;
    var own: [2]f64 = .{ 0.0, 0.0 };
    for (a, b) |x, y| {
        both += (x - mean[0]) * (y - mean[1]);
        own = .{ own[0] + (x - mean[0]) * (x - mean[0]), own[1] + (y - mean[1]) * (y - mean[1]) };
    }
    return both / @sqrt(own[0] * own[1]);
}

test "LFO random: both LFOs of all four layers draw values of their own, the same ones in every engine and after a reset (WP-037)" {
    const P = param.ParamID;
    const take = try std.testing.allocator.create([3]RandomTake);
    defer std.testing.allocator.destroy(take);
    for (take[0..2], 0..) |*t, run| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        const held: f64 = @floatFromInt(@intFromEnum(lfo_mod.Waveform.sample_and_hold));
        for (0..4) |layer| {
            test_support.set_layer(eng, layer, P.layer_on, 1.0);
            inline for (.{ P.lfo_waveform, P.lfo2_waveform }) |id| test_support.set_layer(eng, layer, id, held);
            inline for (.{ P.lfo_depth, P.lfo2_depth }) |id| test_support.set_layer(eng, layer, id, 1.0);
        }
        try t.fill(eng);
        if (run == 0) {
            // As the command `reset`: all sound off first. The reset alone
            // leaves a held note, and the LFOs would not wait for the next.
            eng.handle_midi_event(&[_]u8{ 0xB0, 120, 0 });
            var out_l: [BLOCK_SIZE]f32 = undefined;
            var out_r: [BLOCK_SIZE]f32 = undefined;
            for (0..40) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
            try std.testing.expect(!eng.voice_manager.any_active());
            eng.handle_midi_event(&[_]u8{ engine_zig.MIDI_SYSTEM_RESET, 0, 0 });
            try take[2].fill(eng);
        }
    }
    // Independent values scatter by 1 / sqrt(1000) = 0.032 about 0: a limit
    // of 0.1 is three times that.
    var largest: f64 = 0.0;
    for (0..8) |a| for (a + 1..8) |b| {
        const r = @abs(correlation(&take[0].values[a / 2][a % 2], &take[0].values[b / 2][b % 2]));
        if (r >= 0.1) std.debug.print("[LFO] layer {d} LFO {d} and layer {d} LFO {d}: {d:.4}\n", .{ a / 2 + 1, a % 2 + 1, b / 2 + 1, b % 2 + 1, r });
        largest = @max(largest, r);
    };
    var loudest: f64 = 0.0;
    for (take[0].values) |layer| for (layer) |run| for (run) |v| {
        loudest = @max(loudest, @abs(v));
    };
    std.debug.print("[LFO] random values of eight LFOs: largest correlation over 1000 values {d:.4}, loudest {d:.4}\n", .{ largest, loudest });
    try std.testing.expect(loudest > 0.5);
    try std.testing.expect(largest < 0.1);
    for (take[1..3]) |*t| for (0..4) |layer| for (0..2) |k| {
        try std.testing.expectEqualSlices(f64, &take[0].values[layer][k], &t.values[layer][k]);
    };
}

test "LFO random: with a retrigger each note begins on a value of its own, the first one too, and the smooth wave goes on from there without a step (WP-037)" {
    const sr: f32 = 1024.0;
    for ([_]lfo_mod.Waveform{ .sample_and_hold, .smooth_random }) |wave| {
        for ([_]lfo_mod.RetriggerMode{ .sync, .random }) |mode| {
            var pool = lfo_mod.LFOPool.init();
            pool.configure(0, 1.0, 1.0, wave, mode, .bipolar, 0.0, 0.0, 0.0, sr);
            const lfo = &pool.lfos[0];
            var starts: [8]f32 = undefined;
            for (&starts) |*start| {
                pool.retrigger_all();
                start.* = lfo.process_sample(sr);
                // Half a period: from phase 0 the next note comes before a wrap.
                var last = start.*;
                for (0..511) |_| {
                    const v = lfo.process_sample(sr);
                    // The curve climbs by at most 3 a period, from value to
                    // value at most 2 apart; 1e-6 for the rounding.
                    if (wave == .smooth_random) try std.testing.expect(@abs(v - last) <= 3.0 / sr + 1e-6);
                    last = v;
                }
            }
            for (starts, 0..) |start, i| {
                std.debug.print("[LFO] {s}, retrigger {s}, note {d} begins at {d:.4}\n", .{ @tagName(wave), @tagName(mode), i + 1, start });
                try std.testing.expect(start != 0.0);
                if (i > 0) try std.testing.expect(start != starts[i - 1]);
            }
        }
    }
}

test "LFO random: a rate beyond its range plays as the end of the range, sounding and at rest" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    for ([_]param.ParamID{ .lfo_waveform, .lfo2_waveform }) |wave| test_support.set_layer(eng, 0, wave, 7.0);
    for ([_][2]f64{ .{ 1.0e300, 20.0 }, .{ -1.0e300, 0.01 } }) |case| {
        for ([_]param.ParamID{ .lfo_rate, .lfo2_rate }) |rate| test_support.set_layer(eng, 0, rate, case[0]);
        for ([_]bool{ false, true }) |sounding| {
            eng.handle_midi_event(&[_]u8{ if (sounding) 0x90 else 0x80, 60, 100 });
            for (0..20) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
            for (eng.part_at(0).lfo_pool.lfos[0..2]) |*lfo| {
                try std.testing.expectApproxEqRel(@as(f32, @floatCast(case[1])), lfo.rate, 1e-6);
                try std.testing.expect(lfo.phase >= 0.0 and lfo.phase < 1.0);
            }
        }
        eng.handle_midi_event(&[_]u8{ 0x80, 60, 0 });
    }
}

test "matrix: the amount of the one route goes through zero and nothing else begins to move" {
    // With no slot above 0.001 the engine took the first LFO to the cutoff
    // by itself, 0.65 octaves either way. A route from that LFO to the pitch
    // whose amount was turned through zero moved the cutoff just there, and
    // one to the cutoff itself jumped to 0.65. The sound with the amount at
    // zero is the sound without the LFO.
    const blocks = 64;
    var still: [blocks * BLOCK_SIZE]f32 = undefined;
    var pitch_at_zero: [blocks * BLOCK_SIZE]f32 = undefined;
    var cutoff_at_zero: [blocks * BLOCK_SIZE]f32 = undefined;
    var as_begun: [blocks * BLOCK_SIZE]f32 = undefined;
    for ([_]*[blocks * BLOCK_SIZE]f32{ &still, &pitch_at_zero, &cutoff_at_zero, &as_begun }, [_]f64{ 0.0, 1.0, 1.0, 1.0 }, [_]?f64{ 2.0, 2.0, 0.0, null }) |out, depth, target| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        const ps = &eng.param_state;
        ps.set_param(.osc1_engine, 1.0); // saw
        ps.set_param(.filter_cutoff, 1000.0);
        ps.set_param(.lfo_rate, 8.0);
        ps.set_param(.lfo_depth, depth);
        if (target) |to| {
            ps.set_param(@enumFromInt(param.MOD_MATRIX_BASE), 0.0);
            ps.set_param(@enumFromInt(param.MOD_MATRIX_BASE + 1), to); // pitch or cutoff
            ps.set_param(@enumFromInt(param.MOD_MATRIX_BASE + 2), 0.0);
        }
        eng.handle_midi_event(&[_]u8{ 0x90, 48, 100 });
        var right: [BLOCK_SIZE]f32 = undefined;
        for (0..blocks) |b| eng.process(out[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &right, BLOCK_SIZE);
    }
    var peak: f32 = 0.0;
    var moved: [3]f32 = .{ 0.0, 0.0, 0.0 };
    for (still, pitch_at_zero, cutoff_at_zero, as_begun) |x, pitch, cutoff, begun| {
        peak = @max(peak, @abs(x));
        for (&moved, [_]f32{ pitch, cutoff, begun }) |*most, y| most.* = @max(most.*, @abs(y - x));
    }
    std.debug.print("\nroute at zero: the sound moves by {d:.6} (pitch) and {d:.6} (cutoff) of a peak of {d:.3}; as the sound begins, with its route, by {d:.6}\n", .{ moved[0], moved[1], peak, moved[2] });
    try std.testing.expect(peak > 0.01);
    try std.testing.expectEqual(@as(f32, 0.0), moved[0]);
    try std.testing.expectEqual(@as(f32, 0.0), moved[1]);
    // The depth of the LFO moves the cutoff of a sound that has not been touched.
    try std.testing.expect(moved[2] > 0.01 * peak);
}

test "matrix: a sound as it begins goes 0.65 octaves either way with the first LFO, and stands still without its route" {
    // As far as it went while the engine took the LFO there by itself. A
    // square LFO of 1 Hz stands at either end long enough to be read: as
    // loud there as the same saw under a cutoff that is set to that place.
    const seen = struct {
        /// The level between 0.25 and 0.45 s and between 0.75 and 0.95 s.
        fn levels(cutoff: f64, depth: f64, route: bool) ![2]f64 {
            const eng = try create_test_engine();
            defer destroy_test_engine(eng);
            const ps = &eng.param_state;
            ps.set_param(.osc1_engine, 1.0); // saw
            ps.set_param(.filter_cutoff, cutoff);
            ps.set_param(.lfo_waveform, 2.0); // square
            ps.set_param(.lfo_rate, 1.0);
            ps.set_param(.lfo_depth, depth);
            if (!route) ps.set_param(@enumFromInt(param.MOD_MATRIX_BASE + 2), 0.0);
            // The partials of this note stand around the cutoff: its level tells where the cutoff is.
            eng.handle_midi_event(&[_]u8{ 0x90, 84, 100 });
            var left: [BLOCK_SIZE]f32 = undefined;
            var right: [BLOCK_SIZE]f32 = undefined;
            var power: [2]f64 = .{ 0.0, 0.0 };
            var count: [2]f64 = .{ 0.0, 0.0 };
            for (0..330) |b| {
                eng.process(&left, &right, BLOCK_SIZE);
                const at = @as(f64, @floatFromInt(b * BLOCK_SIZE)) / 44100.0;
                const half: usize = if (at < 0.5) 0 else 1;
                const within = at - 0.5 * @as(f64, @floatFromInt(half));
                if (within < 0.25 or within > 0.45) continue;
                for (left) |x| power[half] += @as(f64, x) * x;
                count[half] += BLOCK_SIZE;
            }
            return .{ 10.0 * @log10(power[0] / count[0]), 10.0 * @log10(power[1] / count[1]) };
        }
    }.levels;
    const moved = try seen(1000.0, 1.0, true);
    const up = try seen(1000.0 * @exp2(0.65), 0.0, true);
    const down = try seen(1000.0 * @exp2(-0.65), 0.0, true);
    const taken_out = try seen(1000.0, 1.0, false);
    const still = try seen(1000.0, 0.0, true);
    std.debug.print("\ninit under its LFO: {d:.3} and {d:.3} dB; cutoff set 0.65 octaves up {d:.3}, down {d:.3}; without its route {d:.3} and {d:.3}, at rest {d:.3} and {d:.3}\n", .{ moved[0], moved[1], up[0], down[1], taken_out[0], taken_out[1], still[0], still[1] });
    try std.testing.expect(up[0] - down[1] > 1.0);
    try std.testing.expectApproxEqAbs(up[0], moved[0], 0.05);
    try std.testing.expectApproxEqAbs(down[1], moved[1], 0.05);
    try std.testing.expectEqual(still, taken_out);
}

/// The largest second difference of a recording: of a steady sine its size times the square of its angle a sample, of a step the step itself.
fn sharpest_kink(samples: []const f32) f64 {
    var largest: f64 = 0.0;
    for (samples[0 .. samples.len - 2], samples[1 .. samples.len - 1], samples[2..]) |a, b, c|
        largest = @max(largest, @abs(@as(f64, a) - 2.0 * @as(f64, b) + @as(f64, c)));
    return largest;
}

test "expression: a note's bend, pressure and slide thrown under it move the sound without a step" {
    // One sine on a member channel; the expression jumps over its way and
    // back, sixteen times, each time elsewhere in the wave. The kink of each
    // jump is held against that of the sine at rest, before or after, the
    // larger of the two: for the bend that is the higher tone.
    //
    // The limit from the curvature. At rest the sine (C5 at 44.1 kHz) has a
    // kink of 0.00556 of its size, an octave up 0.0222. The glide of the
    // pressure and the slide (two poles of 2.5 ms, straight lines of 16
    // samples) changes its slope by 0.00114 of the way a sample at most: 1.10
    // times the kink at rest for the pressure's way, 1.14 for the slide's. A
    // step of 1 % of the level adds 0.01: 2.8 times, against the higher tone
    // 1.45. So 1.3 lets every glide through and no step of 1 %.
    const LIMIT = 1.3;
    const Case = struct { name: []const u8, source: f64, low: [3]u8, high: [3]u8, len: usize, kinks: f64 };
    const octave: u14 = 8192 + 8191 / 4; // 12 of the 48 semitones of a member's bend
    const cases = [_]Case{
        // An octave up: twice the angle a sample, four times the kink of the sine at rest.
        .{ .name = "bend", .source = 0.0, .low = .{ 0xE1, 0x00, 0x40 }, .high = .{ 0xE1, octave & 0x7F, octave >> 7 }, .len = 3, .kinks = 4.0 },
        // To the level by -0.5: half as loud at the top.
        .{ .name = "pressure", .source = 5.0, .low = .{ 0xD1, 0, 0 }, .high = .{ 0xD1, 127, 0 }, .len = 2, .kinks = 0.5 },
        // Two-sided about its middle: from one and a half to a half.
        .{ .name = "slide", .source = 16.0, .low = .{ 0xB1, 74, 0 }, .high = .{ 0xB1, 74, 127 }, .len = 3, .kinks = 1.0 / 3.0 },
    };
    const jumps = 16;
    const each = 8 * BLOCK_SIZE; // 23 ms: more than nine time constants of the slowest
    for (cases) |case| {
        const eng = try sine_test_engine(0);
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.mpe_on, 1.0);
        if (case.source != 0.0) {
            const slot0 = param.MOD_MATRIX_BASE;
            eng.param_state.set_param(@enumFromInt(slot0), case.source);
            eng.param_state.set_param(@enumFromInt(slot0 + 1), 3.0); // the level
            eng.param_state.set_param(@enumFromInt(slot0 + 2), -0.5);
        }
        var left: [(jumps + 1) * each]f32 = undefined;
        var right: [(jumps + 1) * each]f32 = undefined;
        test_support.render_bus(eng, left[0..BLOCK_SIZE], right[0..BLOCK_SIZE]); // a block takes the parameters: the note is a member's
        eng.handle_midi_event(case.low[0..case.len]);
        eng.handle_midi_event(&[_]u8{ 0x91, 72, 100 });
        test_support.render_bus(eng, left[0 .. 64 * BLOCK_SIZE], right[0 .. 64 * BLOCK_SIZE]); // the note's start
        for (0..jumps + 1) |jump| {
            if (jump > 0) eng.handle_midi_event((if (jump % 2 == 1) case.high else case.low)[0..case.len]);
            test_support.render_bus(eng, left[jump * each ..][0..each], right[jump * each ..][0..each]);
        }
        var worst: f64 = 0.0;
        var planted: f64 = 0.0;
        for (1..jumps + 1) |jump| {
            // At rest: the last two blocks before the jump and after it.
            const before = sharpest_kink(left[jump * each - 2 * BLOCK_SIZE .. jump * each]);
            const after = sharpest_kink(left[(jump + 1) * each - 2 * BLOCK_SIZE .. (jump + 1) * each]);
            // The jump arrived, and all of it.
            try std.testing.expectApproxEqRel(case.kinks, if (jump % 2 == 1) after / before else before / after, 0.03);
            var thrown = left[jump * each - 2 ..][0 .. 6 * BLOCK_SIZE].*;
            worst = @max(worst, sharpest_kink(&thrown) / @max(before, after));
            // The same with a step of 1 % put in, at a crest once the glide is nearly there.
            var crest: usize = 2 * BLOCK_SIZE;
            for (2 * BLOCK_SIZE..4 * BLOCK_SIZE) |i| {
                if (@abs(thrown[i]) > @abs(thrown[crest])) crest = i;
            }
            for (thrown[crest..]) |*x| x.* *= 1.01;
            planted = @max(planted, sharpest_kink(&thrown) / @max(before, after));
        }
        std.debug.print("\n[expression] {s}: the sharpest kink of {d} jumps is {d:.3} times that of the sine at rest, with a step of 1 % put in {d:.3} times\n", .{ case.name, jumps, worst, planted });
        try std.testing.expect(worst < LIMIT);
        try std.testing.expect(planted > LIMIT);
    }
}
