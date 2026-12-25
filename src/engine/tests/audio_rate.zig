//! The engine's tests: the LFOs at audio rate, on the pitch and on the cutoff.

const std = @import("std");
const param = @import("../param.zig");
const engine_zig = @import("../engine.zig");
const spectrum = @import("../../dsp/utilities/spectrum.zig");
const lfo_mod = @import("../../dsp/lfo.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;

const test_support = @import("support.zig");
const create_test_engine = test_support.create_test_engine;
const destroy_test_engine = test_support.destroy_test_engine;
const render_bus = test_support.render_bus;
const sine_test_engine = test_support.sine_test_engine;

const testing = std.testing;
const SR = 44100.0;

/// Slot `slot` of the matrix: LFO `lfo` (0 or 1) to `target`.
fn route(eng: *Engine, slot: usize, lfo: f64, target: f64, amount: f64) void {
    const base = param.MOD_MATRIX_BASE + slot * param.MOD_MATRIX_SLOT_STRIDE;
    eng.param_state.set_param(@enumFromInt(base), lfo);
    eng.param_state.set_param(@enumFromInt(base + 1), target);
    eng.param_state.set_param(@enumFromInt(base + 2), amount);
}

/// LFO 1 at audio rate: `hz` is what it runs at.
fn fast_lfo(eng: *Engine, hz: f64) void {
    eng.param_state.set_param(.lfo_rate, hz / 250.0);
    eng.param_state.set_param(.lfo_depth, 1.0);
    eng.param_state.set_param(.lfo_audio, 1.0);
}

fn db_of(part: f64, whole: f64) f64 {
    return 10.0 * std.math.log10(@max(part, 1e-30) / whole);
}

test "LFO at audio rate: the switch makes the rate 250 times the knob's, the key moves it, the tempo goes before both, and a sound without them keeps its rates" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    eng.param_state.set_param(.lfo_rate, 2.0);
    eng.param_state.set_param(.lfo2_rate, 7.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 72, 100 }); // an octave over the pivot
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    const part = eng.part_at(0);
    try testing.expectEqual(@as(f32, 2.0), part.lfo_pool.lfos[0].rate);
    try testing.expectEqual(@as(f32, 7.0), part.lfo_pool.lfos[1].rate);
    eng.param_state.set_param(.lfo_keytrack, 1.0);
    eng.param_state.set_param(.lfo2_keytrack, 0.5);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try testing.expectApproxEqRel(@as(f32, 4.0), part.lfo_pool.lfos[0].rate, 1e-5);
    try testing.expectApproxEqRel(@as(f32, 7.0 * std.math.sqrt2), part.lfo_pool.lfos[1].rate, 1e-5);
    eng.param_state.set_param(.lfo_audio, 1.0);
    eng.param_state.set_param(.lfo2_audio, 1.0);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try testing.expectApproxEqRel(@as(f32, 1000.0), part.lfo_pool.lfos[0].rate, 1e-5);
    try testing.expectApproxEqRel(@as(f32, 1750.0 * std.math.sqrt2), part.lfo_pool.lfos[1].rate, 1e-5);
    try testing.expect(part.audio_rate.fast[0] and part.audio_rate.fast[1]);
    eng.param_state.set_param(.lfo_sync, 1.0);
    eng.param_state.set_param(.lfo2_sync, 1.0);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try testing.expect(part.lfo_pool.lfos[0].rate < 100.0 and part.lfo_pool.lfos[1].rate < 100.0);
    try testing.expect(!part.audio_rate.fast[0] and !part.audio_rate.fast[1]);
}

/// What is left of `x` when the sine of the phases `turns` is taken out of
/// it, against the whole, in dB: size and start are fitted.
fn beside_the_sine(x: []const f32, turns: []const f64) f64 {
    var ss: f64 = 0.0;
    var cc: f64 = 0.0;
    var sc: f64 = 0.0;
    var xs: f64 = 0.0;
    var xc: f64 = 0.0;
    var whole: f64 = 0.0;
    for (x, turns) |v, t| {
        const s = @sin(2.0 * std.math.pi * t);
        const c = @cos(2.0 * std.math.pi * t);
        ss += s * s;
        cc += c * c;
        sc += s * c;
        xs += s * v;
        xc += c * v;
        whole += @as(f64, v) * v;
    }
    const det = ss * cc - sc * sc;
    const a = (xs * cc - xc * sc) / det;
    const b = (xc * ss - xs * sc) / det;
    var left: f64 = 0.0;
    for (x, turns) |v, t| {
        const e = v - a * @sin(2.0 * std.math.pi * t) - b * @cos(2.0 * std.math.pi * t);
        left += e * e;
    }
    return db_of(left, whole);
}

test "LFO at audio rate: a sine under it is the sine of the closed form, at rates beside the block's and on a multiple of it" {
    const n = 32 * BLOCK_SIZE;
    var worst: f64 = -400.0;
    // 689.0625 Hz is twice the rate of the blocks: the mean of a block of it is 0.
    for ([_]f64{ 100.0, 500.0, 689.0625, 2000.0, 4000.0 }) |hz| {
        const eng = try sine_test_engine(0);
        defer destroy_test_engine(eng);
        fast_lfo(eng, hz);
        route(eng, 0, 0.0, 2.0, 1.0); // 200 cents either way
        eng.handle_midi_event(&[_]u8{ 0x90, 81, 100 }); // 880 Hz
        var sound: [n]f32 = undefined;
        var turns: [n]f64 = undefined;
        var right: [n]f32 = undefined;
        render_bus(eng, &sound, &right);
        var at: f64 = 0.0;
        const part = eng.part_at(0);
        for (0..n / BLOCK_SIZE) |b| {
            render_bus(eng, sound[b * BLOCK_SIZE ..][0..BLOCK_SIZE], right[0..BLOCK_SIZE]);
            for (turns[b * BLOCK_SIZE ..][0..BLOCK_SIZE], part.lfo_bufs[0]) |*t, v| {
                t.* = at;
                at += 880.0 * std.math.exp2(200.0 * @as(f64, v) / 1200.0) / SR;
            }
        }
        var still: [n]f64 = undefined;
        for (&still, 0..) |*t, i| t.* = 880.0 * @as(f64, @floatFromInt(i)) / SR;
        const now = beside_the_sine(&sound, &turns);
        std.debug.print("\n  sine 880 Hz, LFO {d:.1} Hz, 200 cents: beside the closed form {d:.1} dB; a sine that stands {d:.1} dB\n", .{ hz, now, beside_the_sine(&sound, &still) });
        worst = @max(worst, now);
    }
    // The phase in f32 leaves -95 dB.
    try testing.expect(worst < -80.0);
}

const Source = struct {
    name: []const u8,
    engine: u8,
    voices: f64 = 1.0,
    key: u8 = 60,
};

/// A held note under an LFO at audio rate, called for `step` samples at a time.
fn held(source: Source, hz: f64, cutoff: f64, step: usize, out: []f32) !void {
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.wt_factory = try engine_zig.shared_wavetables.factory();
    for (&eng.parts) |*part| part.wt_engine = eng.wt_factory.?;
    eng.param_state.set_param(.osc1_engine, @floatFromInt(source.engine));
    eng.param_state.set_param(.osc1_uni_count, source.voices);
    eng.param_state.set_param(.osc1_uni_detune, 0.1);
    fast_lfo(eng, hz);
    route(eng, 0, 0.0, 2.0, 0.5);
    if (cutoff > 0.0) {
        eng.param_state.set_param(.filter_bypass, 0.0);
        eng.param_state.set_param(.filter_cutoff, cutoff);
        route(eng, 1, 0.0, 0.0, 1.0);
    }
    eng.handle_midi_event(&[_]u8{ 0x90, source.key, 100 });
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    // What glides at the start of a note once a block has arrived by then.
    var at: usize = 0;
    const from = 24 * BLOCK_SIZE;
    while (at < from + out.len) : (at += step) {
        eng.process(l[0..step], r[0..step], @intCast(step));
        if (at >= from) @memcpy(out[at - from ..][0..step], l[0..step]);
    }
}

test "LFO at audio rate: what follows it in blocks of 128 is what it is sample by sample" {
    const n = 16 * BLOCK_SIZE;
    const sources = [_]Source{
        .{ .name = "saw", .engine = 1 },
        .{ .name = "saw, unison 8", .engine = 1, .voices = 8.0 },
        .{ .name = "saw, unison 16", .engine = 1, .voices = 16.0 },
        .{ .name = "wavetable", .engine = param.OSC_ENGINE_WAVETABLE },
        .{ .name = "wavetable, unison 8", .engine = param.OSC_ENGINE_WAVETABLE, .voices = 8.0 },
        .{ .name = "FM", .engine = param.OSC_ENGINE_FM },
        .{ .name = "phase distortion", .engine = param.OSC_ENGINE_PHASE_DISTORTION },
        .{ .name = "string", .engine = param.OSC_ENGINE_PHYSICAL },
        .{ .name = "formant", .engine = param.OSC_ENGINE_FORMANT },
    };
    // A turn of 150 Hz is longer than a block: the tables of an oscillator
    // have to stand still then too.
    const Ride = struct { hz: f64, cutoff: f64 };
    const rides = [_]Ride{ .{ .hz = 150.0, .cutoff = 0.0 }, .{ .hz = 2000.0, .cutoff = 0.0 }, .{ .hz = 2000.0, .cutoff = 2000.0 }, .{ .hz = 4000.0, .cutoff = 2000.0 } };
    for (sources) |source| for (rides) |ride| {
        var blocks: [n]f32 = undefined;
        var samples: [n]f32 = undefined;
        try held(source, ride.hz, ride.cutoff, BLOCK_SIZE, &blocks);
        try held(source, ride.hz, ride.cutoff, 1, &samples);
        var left: f64 = 0.0;
        var whole: f64 = 0.0;
        for (blocks, samples) |a, b| {
            left += (@as(f64, a) - b) * (@as(f64, a) - b);
            whole += @as(f64, b) * b;
        }
        std.debug.print("\n  {s}, LFO {d:.0} Hz, on the cutoff too {}: {d:.1} dB beside, rms {d:.4}", .{ source.name, ride.hz, ride.cutoff > 0.0, db_of(left, whole), @sqrt(whole / n) });
        try testing.expect(whole / n > 1e-4);
        try testing.expect(db_of(left, whole) < -90.0);
    };
    std.debug.print("\n", .{});
}

test "LFO at audio rate: under it a saw folds back no more than its own sidebands" {
    // The LFO at twice the note: every partial and every sideband is on a
    // multiple of the note, and what folds at 44.1 kHz is not. The note is
    // just under the end of a table's range, and the LFO takes it over: with
    // the table of the note alone the highest partials fold themselves.
    const note = 1150.0;
    const n = 16384;
    const amount = 0.5;
    // In a block of its own the saw looks for the highest pitch itself; sample
    // by sample (here for a sync of the silent oscillator 3) it has the one of
    // the part.
    for ([_]f64{ 0.0, 1.0 }) |sync| {
        const eng = try sine_test_engine(0);
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, 1.0);
        eng.param_state.set_param(.osc3_sync, sync);
        fast_lfo(eng, 2.0 * note);
        route(eng, 0, 0.0, 2.0, amount);
        // The mean of 2^(x sin) over a turn is over 1: the note is that much lower.
        var mean: f64 = 0.0;
        for (0..4096) |i| mean += std.math.exp2(amount * 200.0 / 1200.0 * @sin(2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / 4096.0)) / 4096.0;
        eng.param_state.set_param(.tuning_ref_note, 84.0);
        eng.param_state.set_param(.tuning_ref_hz, note / mean);
        eng.handle_midi_event(&[_]u8{ 0x90, 84, 100 });
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        for (0..60) |_| eng.process(&l, &r, BLOCK_SIZE);
        const re = try testing.allocator.alloc(f64, n);
        defer testing.allocator.free(re);
        const im = try testing.allocator.alloc(f64, n);
        defer testing.allocator.free(im);
        @memset(im, 0.0);
        for (0..n / BLOCK_SIZE) |b| {
            eng.process(&l, &r, BLOCK_SIZE);
            for (re[b * BLOCK_SIZE ..][0..BLOCK_SIZE], l, 0..) |*x, v, i| {
                const at = 2.0 * std.math.pi * @as(f64, @floatFromInt(b * BLOCK_SIZE + i)) / n;
                x.* = v * (0.35875 - 0.48829 * @cos(at) + 0.14128 * @cos(2.0 * at) - 0.01168 * @cos(3.0 * at));
            }
        }
        spectrum.transform(re, im);
        var on: f64 = 0.0;
        var low: f64 = 0.0;
        var high: f64 = 0.0;
        for (1..n / 2) |k| {
            const hz = @as(f64, @floatFromInt(k)) * SR / n;
            const off = @abs(hz - note * @round(hz / note));
            const p = re[k] * re[k] + im[k] * im[k];
            if (off < 30.0) on += p else if (hz < 10000.0) low += p else high += p;
        }
        std.debug.print("\n  saw 1150 Hz, LFO 2300 Hz, 100 cents, {s}: folded back under 10 kHz {d:.1} dB, over it {d:.1} dB\n", .{ if (sync > 0.0) "sample by sample" else "in a block", db_of(low, on), db_of(high, on) });
        try testing.expect(db_of(low, on) < -85.0);
        // The highest partials are under half the sample rate, some of their
        // sidebands are not.
        try testing.expect(db_of(high, on) < -50.0);
    }
}

test "LFO at audio rate: the switch and the route under a held note make no step in the cutoff nor in the pitch" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.lfo_rate, 2.0);
    eng.param_state.set_param(.lfo_depth, 1.0);
    eng.param_state.set_param(.filter_cutoff, 1500.0);
    route(eng, 0, 0.0, 0.0, 1.0);
    route(eng, 1, 0.0, 2.0, 1.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 48, 100 });
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    const part = eng.part_at(0);
    var last: [2]f64 = .{ 0.0, 0.0 };
    var at_change: [2]f64 = .{ 0.0, 0.0 };
    var between: [2]f64 = .{ 0.0, 0.0 };
    // The pitch of what cannot follow such an LFO (the string).
    var slow_last: f64 = 0.0;
    var slow_step: f64 = 0.0;
    for (0..200) |b| {
        const changes = b >= 40 and b % 20 == 0;
        switch (b) {
            40 => eng.param_state.set_param(.lfo_audio, 1.0),
            60 => route(eng, 0, 0.0, 0.0, 0.0),
            80 => route(eng, 0, 0.0, 0.0, 1.0),
            100 => route(eng, 1, 0.0, 2.0, 0.0),
            120 => route(eng, 1, 0.0, 2.0, 1.0),
            140 => eng.param_state.set_param(.lfo_audio, 0.0),
            160 => eng.param_state.set_param(.lfo_audio, 1.0),
            180 => for (0..2) |slot| route(eng, slot, 7.0, 0.0, 0.0),
            else => {},
        }
        eng.process(&l, &r, BLOCK_SIZE);
        const ramp = &part.part_block.pitch_ramp;
        for (part.part_block.cutoff_buf, ramp, 0..) |c, p, i| {
            const now = [2]f64{ std.math.log2(@as(f64, c)), 1200.0 * std.math.log2(@as(f64, p) / ramp[BLOCK_SIZE - 1] * part.pitch_mod_prev) };
            if (b >= 20) for (now, last, 0..) |x, y, k| {
                const most = if (changes and i < 2) &at_change[k] else &between[k];
                most.* = @max(most.*, @abs(x - y));
            };
            last = now;
        }
        const block = &part.part_block;
        for (if (block.has_pitch_slow) &block.pitch_slow else ramp) |factor| {
            const cents = 1200.0 * std.math.log2(@as(f64, factor) * block.pitch_mod_mult);
            if (b >= 20) slow_step = @max(slow_step, @abs(cents - slow_last));
            slow_last = cents;
        }
    }
    std.debug.print("\n  the largest step of a sample: cutoff {d:.4} octaves at a change, {d:.4} between; pitch {d:.3} cents at a change, {d:.3} between; without the LFO {d:.3} cents\n", .{ at_change[0], between[0], at_change[1], between[1], slow_step });
    // The pitch without the LFO goes in a straight line through a block, at
    // the most over the 200 cents the LFO has when it is slow. The line is one
    // of the frequency: in cents its first step is the largest.
    const line = 1200.0 * std.math.log2(1.0 + (std.math.exp2(200.0 / 1200.0) - 1.0) / @as(f64, BLOCK_SIZE));
    try testing.expect(slow_step > 0.0 and slow_step < 1.01 * line);
    // No more than the LFO itself moves them.
    for (at_change, between) |change, own| try testing.expect(own > 0.0 and change <= own);
}

test "LFO at audio rate: its saw, square and triangle fold nothing back, at 20 Hz and without the switch they are the shapes as they are written" {
    @import("../../dsp/mip_tables.zig").init();
    const n = 4096;
    // A rate on a bin that divides nothing: what folds is on another.
    for ([_]lfo_mod.Waveform{ .saw, .square, .triangle, .step_seq, .custom }) |wave| for ([_]usize{ 47, 171, 419 }) |bin| {
        var lfo = lfo_mod.LFO{ .rate = @as(f32, @floatFromInt(bin)) / n * 48000.0, .waveform = wave, .active = true, .in_band = true };
        // What is drawn: eight steps up and down, a sine in 64 points.
        for (&lfo.steps, 0..) |*v, i| v.* = if (i % 2 == 0) 1.0 else -0.25 * @as(f32, @floatFromInt(i / 2));
        for (&lfo.custom_table, 0..) |*v, i| v.* = @sin(2.0 * std.math.pi * @as(f32, @floatFromInt(i)) / 64.0);
        var re: [n]f64 = undefined;
        var im: [n]f64 = .{0.0} ** n;
        for (&re) |*v| v.* = lfo.process_sample(48000.0);
        spectrum.transform(&re, &im);
        var own: f64 = 0.0;
        var folded: f64 = 0.0;
        for (1..n / 2) |k| {
            const p = re[k] * re[k] + im[k] * im[k];
            if (k % bin == 0) own += p else folded += p;
        }
        std.debug.print("\n  LFO {s} at {d:.0} Hz: folded back {d:.1} dB", .{ @tagName(wave), lfo.rate, db_of(folded, own) });
        // Known and said: what is drawn is not band-limited.
        if (wave == .step_seq or wave == .custom) continue;
        try testing.expect(db_of(folded, own) < -80.0);
        // As written: at audio rate up to 20 Hz, and without it at any rate.
        for ([_]lfo_mod.LFO{
            .{ .rate = lfo_mod.BAND_LIMIT_FROM_HZ, .waveform = wave, .active = true, .in_band = true },
            .{ .rate = 60.0, .waveform = wave, .active = true },
        }) |start| {
            var slow = start;
            for (0..5000) |_| {
                const v = slow.process_sample(48000.0);
                try testing.expectEqual(lfo_mod.LFO.waveform_at(wave, slow.phase), v);
            }
        }
    };
    std.debug.print("\n", .{});
}

test "LFO at audio rate: in mono the key it follows is the one the voice moved to, before its first block too" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.voice_mode, 1.0);
    eng.param_state.set_param(.lfo_rate, 2.0);
    eng.param_state.set_param(.lfo_keytrack, 1.0);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    eng.process(&l, &r, BLOCK_SIZE);
    // An octave up before a block has gone by, and then under the held note.
    for ([_]u8{ 60, 72 }) |key| eng.handle_midi_event(&[_]u8{ 0x90, key, 100 });
    eng.process(&l, &r, BLOCK_SIZE);
    try testing.expectApproxEqRel(@as(f32, 4.0), eng.part_at(0).lfo_pool.lfos[0].rate, 1e-5);
    eng.handle_midi_event(&[_]u8{ 0x90, 84, 100 });
    eng.process(&l, &r, BLOCK_SIZE);
    try testing.expectApproxEqRel(@as(f32, 8.0), eng.part_at(0).lfo_pool.lfos[0].rate, 1e-5);
}
