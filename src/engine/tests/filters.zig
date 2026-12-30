//! The engine's tests: the filters, their routing, drive and changes.
//! Moved out of engine.zig unchanged (2026-11-26): a file for each part of
//! the engine, so that work on different parts does not meet at the end of
//! one file. A new test goes into the file of its part.

const filter = @import("../../dsp/filter.zig");
const std = @import("std");
const voice = @import("../../dsp/voice.zig");
const filter_track = @import("../../dsp/filter_track.zig");
const dc_block = @import("../../dsp/utilities/dc_block.zig");
const formant_mod = @import("../../dsp/formant_filter.zig");
const drift_mod = @import("../../dsp/drift.zig");
const param = @import("../param.zig");

const engine_zig = @import("../engine.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;
const OutputBuses = engine_zig.OutputBuses;
const FilterDrive = engine_zig.FilterDrive;
const run_stepless_filter = engine_zig.run_stepless_filter;

const test_support = @import("support.zig");
const create_test_engine = test_support.create_test_engine;
const destroy_test_engine = test_support.destroy_test_engine;
const generate_blocks = test_support.generate_blocks;
const render_test_note = test_support.render_test_note;
const render_bus = test_support.render_bus;
const rms_of = test_support.rms_of;
const rms_db = test_support.rms_db;
const signal_diff_rms = test_support.signal_diff_rms;

/// White noise through the comb filter at `cutoff`, eight blocks of a held note.
fn render_comb_noise(cutoff: f64, morph: f64, out: []f32) !void {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 4.0); // noise
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.osc2_level, 0.0);
    eng.param_state.set_param(.osc3_level, 0.0);
    eng.param_state.set_param(.sub_level, 0.0);
    eng.param_state.set_param(.filter_type, 2.0); // comb
    eng.param_state.set_param(.filter_cutoff, cutoff);
    eng.param_state.set_param(.filter_resonance, 0.7);
    eng.param_state.set_param(.filter_morph, morph);
    // The cutoff glides to its new value (48 ms time constant): let it arrive.
    var silence_l: [BLOCK_SIZE]f32 = undefined;
    var silence_r: [BLOCK_SIZE]f32 = undefined;
    for (0..200) |_| eng.process(&silence_l, &silence_r, BLOCK_SIZE);
    render_test_note(eng, out.len, out);
}

/// What the SVF of filter 1 or 2 plays by itself: a saw at C3 for half a
/// second, then its oscillator's level at 0 while the note is held; the
/// level in dBFS of the last half of two seconds, and the note's peak.
/// `moves`: the cutoff swings two octaves up and down three times a second.
fn svf_left_alone(second: bool, rate: f32, drive: f64, reso: f64, cutoff: f64, moves: bool) ![2]f64 {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    if (rate != 44100.0) {
        try eng.init_state(rate);
        const empty_table = try engine_zig.shared_wavetables.empty();
        for (&eng.parts) |*part| part.wt_engine = empty_table;
    }
    const ps = &eng.param_state;
    ps.set_param(.osc1_engine, 1.0);
    ps.set_param(.osc1_level, 1.0);
    ps.set_param(.env_sustain, 1.0);
    if (second) {
        ps.set_param(.filter_cutoff, 20000.0);
        ps.set_param(.filter2_type, 1.0);
        ps.set_param(.filter2_cutoff, cutoff);
        ps.set_param(.filter2_resonance, reso);
        ps.set_param(.filter2_drive, drive);
    } else {
        ps.set_param(.filter_type, 0.0);
        ps.set_param(.filter_cutoff, cutoff);
        ps.set_param(.filter_resonance, reso);
        ps.set_param(.filter_drive, drive);
    }
    eng.handle_midi_event(&[_]u8{ 0x90, 48, 100 });
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    const blocks: usize = @intFromFloat(2.0 * rate / BLOCK_SIZE);
    var note: f64 = 0.0;
    var tail: f64 = 0.0;
    var count: usize = 0;
    for (0..blocks) |b| {
        if (b == blocks / 4) ps.set_param(.osc1_level, 0.0);
        if (moves) {
            const t = @as(f64, @floatFromInt(b * BLOCK_SIZE)) / rate;
            const at = std.math.clamp(cutoff * std.math.exp2(2.0 * @sin(2.0 * std.math.pi * 3.0 * t)), 20.0, 20000.0);
            if (second) ps.set_param(.filter2_cutoff, at) else ps.set_param(.filter_cutoff, at);
        }
        eng.process(&l, &r, BLOCK_SIZE);
        for (l) |x| {
            if (b < blocks / 4) note = @max(note, @abs(x));
            if (b >= blocks * 3 / 4) {
                tail += @as(f64, x) * x;
                count += 1;
            }
        }
    }
    return .{ 10.0 * std.math.log10(tail / @as(f64, @floatFromInt(count)) + 1e-20), note };
}

test "filter: the SVF with drive is silent a second after its input, at every cutoff, at rest and swept" {
    // Its drive was a gain of up to four inside a loop solved for a gain of
    // one: both filters whistled for as long as the note was held, at -14
    // dBFS and 11 kHz with the drive and the resonance up.
    var loudest: f64 = -200.0;
    var quietest_note: f64 = 1.0;
    const cases = [_][3]f64{ .{ 0.5, 0.9, 3000.0 }, .{ 1.0, 0.0, 10000.0 }, .{ 1.0, 0.9, 12000.0 } };
    for ([_]bool{ false, true }) |second| {
        for ([_]f32{ 44100.0, 48000.0, 96000.0 }) |rate| for (cases) |c| {
            const got = try svf_left_alone(second, rate, c[0], c[1], c[2], false);
            loudest = @max(loudest, got[0]);
            quietest_note = @min(quietest_note, got[1]);
        };
        for (0..10) |i| for ([_]bool{ false, true }) |moves| {
            const cutoff = 20.0 * std.math.pow(f64, 1000.0, @as(f64, @floatFromInt(i)) / 9.0);
            const got = try svf_left_alone(second, 44100.0, 1.0, 0.9, cutoff, moves);
            loudest = @max(loudest, got[0]);
            if (i > 2) quietest_note = @min(quietest_note, got[1]);
        };
    }
    std.debug.print("\n[SVF] with drive a second after its input: {d:.1} dBFS at the loudest; the quietest note before it peaked at {d:.3}\n", .{ loudest, quietest_note });
    try std.testing.expect(quietest_note > 0.01);
    // Under the noise of 16 bits.
    try std.testing.expect(loudest < -98.0);
}

test "filter: at any drive a quiet sound goes through the SVF as without it, only by as much louder as the stage in front of it, both filters" {
    // Where that stage is straight the drive may move neither the cutoff nor
    // the resonance: what comes out, over the stage's gain, is the sound
    // without the drive, sample for sample and so at every frequency. A saw
    // at C2 has a partial every 65 Hz; 55 dB down the clip bends it by less
    // than 1e-4. The bound, 60 dB under the sound, is a cutoff off by 0.1 %.
    // Behind a driven filter the layer takes the offset out, with a corner of
    // 5 Hz (driven_offset.zig): the sound compared with goes through it too.
    const n = 160 * BLOCK_SIZE;
    const settled = n - 32 * BLOCK_SIZE;
    var plain: [n]f32 = undefined;
    var driven: [n]f32 = undefined;
    var held = true;
    for ([_]bool{ false, true }) |second| for ([_]f64{ 300.0, 2000.0, 9000.0 }) |cutoff| for ([_]f64{ 0.0, 0.05, 0.1, 0.25, 0.5, 0.75, 1.0 }) |drive| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        const ps = &eng.param_state;
        ps.set_param(.osc1_engine, 1.0);
        ps.set_param(.osc1_level, 0.002);
        ps.set_param(.env_sustain, 1.0);
        ps.set_param(.filter_cutoff, if (second) 20000.0 else cutoff);
        if (second) {
            ps.set_param(.filter2_type, 1.0);
            ps.set_param(.filter2_cutoff, cutoff);
            ps.set_param(.filter2_resonance, 0.7);
            ps.set_param(.filter2_drive, drive);
        } else {
            ps.set_param(.filter_type, 0.0);
            ps.set_param(.filter_resonance, 0.7);
            ps.set_param(.filter_drive, drive);
        }
        eng.handle_midi_event(&[_]u8{ 0x90, 36, 100 });
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        // The controls glide to their values first.
        for (0..400) |_| eng.process(&l, &r, BLOCK_SIZE);
        const out: []f32 = if (drive == 0.0) &plain else &driven;
        var right: [n]f32 = undefined;
        render_bus(eng, out, &right);
        if (drive == 0.0) {
            try std.testing.expect(rms_db(&plain) > -100.0);
            const keep = dc_block.keep_for(5.0, eng.sample_rate);
            var x_before: f32 = plain[0];
            var y_before: f32 = plain[0];
            for (&plain) |*x| x.* = dc_block.step(f32, x.*, &x_before, &y_before, keep);
            continue;
        }
        const stage = FilterDrive.at(@floatCast(drive), .svf);
        const gain: f64 = @as(f64, stage.gain) * stage.back;
        var apart: f64 = 0.0;
        var whole: f64 = 0.0;
        for (plain[settled..], driven[settled..]) |x, y| {
            const d = @as(f64, y) / gain - x;
            apart += d * d;
            whole += @as(f64, x) * x;
        }
        const db = 10.0 * std.math.log10(apart / whole + 1e-20);
        const good = db < -60.0;
        std.debug.print("\n  filter {d}, cutoff {d} Hz, drive {d}: {d:.2} dB louder, {d:.1} dB from the sound without it: {s}\n", .{ @as(u8, if (second) 2 else 1), cutoff, drive, 20.0 * std.math.log10(gain), db, if (good) "held" else "FAILED" });
        held = held and good;
    };
    try std.testing.expect(held);
}

test "filter 2: its drive leaves the cutoff and the resonance where they are, and the level" {
    const rate: f32 = 48000.0;
    const n = 24000;
    const buf = try std.testing.allocator.alloc(f32, 3 * n);
    defer std.testing.allocator.free(buf);
    const in = buf[0..n];
    const out = [2][]f32{ buf[n .. 2 * n], buf[2 * n ..] };
    const coeffs = [_]filter.SvfCoeffs{filter.make_voice_coeffs(2000.0, 0.7, rate)} ** BLOCK_SIZE;
    const run = struct {
        fn f(x: []const f32, y: []f32, c: []const filter.SvfCoeffs, drive: f32) void {
            const drives = [_]f32{drive} ** BLOCK_SIZE;
            var state = [_]f64{0.0} ** 4;
            var at: usize = 0;
            while (at + BLOCK_SIZE <= x.len) : (at += BLOCK_SIZE) engine_zig.run_filter2(x[at..][0..BLOCK_SIZE], y[at..][0..BLOCK_SIZE], &state, c, &drives, .lp);
        }
    }.f;
    // A sine at -60 dBFS, where the stage in front is straight: what the
    // drive does to it is one number at every frequency.
    var lowest: f64 = 1e9;
    var highest: f64 = -1e9;
    for ([_]f64{ 50.0, 100.0, 300.0, 800.0, 1500.0, 2000.0, 3000.0, 6000.0, 10000.0, 15000.0 }) |hz| {
        for (in, 0..) |*x, i| x.* = @floatCast(1e-3 * @sin(2.0 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / rate));
        run(in, out[0], &coeffs, 0.0);
        run(in, out[1], &coeffs, 1.0);
        const db = 10.0 * std.math.log10(tone_power(out[1][n / 2 .. n - BLOCK_SIZE], hz, rate) / tone_power(out[0][n / 2 .. n - BLOCK_SIZE], hz, rate));
        lowest = @min(lowest, db);
        highest = @max(highest, db);
    }
    // And at full level: a saw and a sine, as FilterDrive balances them.
    var level: [2]f64 = undefined;
    for (&level, 0..) |*db, kind| {
        for (in, 0..) |*x, i| {
            const t = @mod(220.0 * @as(f64, @floatFromInt(i)) / rate, 1.0);
            x.* = @floatCast(if (kind == 0) 2.0 * t - 1.0 else @sin(2.0 * std.math.pi * t));
        }
        run(in, out[0], &coeffs, 0.0);
        run(in, out[1], &coeffs, 1.0);
        db.* = rms_db(out[1][n / 2 .. n - BLOCK_SIZE]) - rms_db(out[0][n / 2 .. n - BLOCK_SIZE]);
    }
    std.debug.print("\n[SVF] filter 2 at full drive against none: at -60 dBFS {d:.3} to {d:.3} dB from 50 Hz to 15 kHz; at full level a saw {d:.2} dB, a sine {d:.2} dB\n", .{ lowest, highest, level[0], level[1] });
    try std.testing.expect(highest - lowest <= 0.2);
}

test "filter bypass: no filter parameter reaches the output" {
    // Two engines with the filters bypassed and as different a filter as
    // they can have: what they play is the same to the last bit. A third
    // one with the first filter in the signal plays something else.
    const a = try create_test_engine();
    defer destroy_test_engine(a);
    const b = try create_test_engine();
    defer destroy_test_engine(b);
    const filtered = try create_test_engine();
    defer destroy_test_engine(filtered);
    for ([_]*Engine{ a, filtered }) |eng| {
        eng.param_state.set_param(.filter_type, 0.0); // SVF low pass
        eng.param_state.set_param(.filter_cutoff, 300.0);
        eng.param_state.set_param(.filter_resonance, 0.8);
    }
    b.param_state.set_param(.filter_type, 2.0); // comb
    b.param_state.set_param(.filter_cutoff, 5000.0);
    b.param_state.set_param(.filter_resonance, 0.5);
    b.param_state.set_param(.filter_drive, 0.7);
    b.param_state.set_param(.filter2_type, 2.0);
    b.param_state.set_param(.filter_keytrack, 1.0);
    a.param_state.set_param(.filter_bypass, 1.0);
    b.param_state.set_param(.filter_bypass, 1.0);

    var out_l: [3][BLOCK_SIZE]f32 = undefined;
    var out_r: [3][BLOCK_SIZE]f32 = undefined;
    const engines = [_]*Engine{ a, b, filtered };
    for (engines) |eng| eng.handle_midi_event(&[_]u8{ 0x90, 45, 100 });
    var difference: f64 = 0.0;
    var energy: f64 = 0.0;
    for (0..60) |block| {
        for (engines, 0..) |eng, index| eng.process(&out_l[index], &out_r[index], BLOCK_SIZE);
        // The switch has faded after 8 ms; from then on nothing of a filter is left.
        if (block < 4) continue;
        try std.testing.expectEqualSlices(f32, &out_l[0], &out_l[1]);
        try std.testing.expectEqualSlices(f32, &out_r[0], &out_r[1]);
        for (out_l[0], out_l[2]) |plain, lowpassed| {
            difference += @as(f64, plain - lowpassed) * (plain - lowpassed);
            energy += @as(f64, plain) * plain;
        }
    }
    try std.testing.expectEqual(@as(f32, 0.0), a.part_at(0).filter_mix);
    try std.testing.expect(energy > 1.0);
    try std.testing.expect(difference > 0.1 * energy);
}

/// The power of `x` at `freq` (Goertzel).
fn tone_power(x: []const f32, freq: f64, sr: f64) f64 {
    const w = 2.0 * std.math.pi * freq / sr;
    const c = 2.0 * @cos(w);
    var s1: f64 = 0.0;
    var s2: f64 = 0.0;
    for (x) |v| {
        const s0 = @as(f64, v) + c * s1 - s2;
        s2 = s1;
        s1 = s0;
    }
    return s1 * s1 + s2 * s2 - c * s1 * s2;
}

test "filter drive: at rest it is not there, at full scale it stays at full scale, and a saw keeps its level" {
    const rest = FilterDrive.at(0.0, .svf);
    try std.testing.expectEqual(@as(f32, 1.0), rest.gain);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), rest.back, 1e-6);
    try std.testing.expectEqual(@as(f32, 0.37), FilterDrive.into(0.37, 1.0));
    // Where it begins it changes a full sound by less than 90 dB under it:
    // the knob's first move is no step.
    const first = FilterDrive.at(FilterDrive.REST, .svf);
    var apart: f32 = 0.0;
    for (0..2001) |i| {
        const x = @as(f32, @floatFromInt(i)) / 1000.0 - 1.0;
        apart = @max(apart, @abs(FilterDrive.into(x, first.gain) * first.back - x));
    }
    std.debug.print("\n[filter drive] its first move: {d:.1} dB under a full sound\n", .{20.0 * @log10(apart)});
    try std.testing.expect(apart < 3.162e-5);

    const drives = [_]f32{ 0.02, 0.25, 0.5, 0.75, 1.0 };
    for (drives) |drive| {
        const d = FilterDrive.at(drive, .svf);
        // Full scale stays full scale, and nothing goes beyond it.
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), FilterDrive.into(1.0, d.gain), 1e-5);
        try std.testing.expectApproxEqAbs(@as(f32, -1.0), FilterDrive.into(-1.0, d.gain), 1e-5);
        // Near zero the slope is the gain: what is quiet goes in that much hotter.
        try std.testing.expectApproxEqRel(d.gain, FilterDrive.into(1e-4, d.gain) / 1e-4, 1e-3);
        // A saw (every value from -1 to 1 as often as any other) and a
        // sine come out of the clip and the gain back with the level they
        // had, the saw as much above as the sine below, and neither by
        // more than 0.75 dB.
        var saw: f64 = 0.0;
        var sine: f64 = 0.0;
        const n = 20000;
        for (0..n) |i| {
            const t = (@as(f32, @floatFromInt(i)) + 0.5) / @as(f32, n);
            const ys = FilterDrive.into(-1.0 + 2.0 * t, d.gain) * d.back;
            saw += @as(f64, ys) * ys;
            const yq = FilterDrive.into(@sin(2.0 * std.math.pi * t), d.gain) * d.back;
            sine += @as(f64, yq) * yq;
        }
        const saw_db = 10.0 * @log10((saw / n) / (1.0 / 3.0));
        const sine_db = 10.0 * @log10((sine / n) / 0.5);
        try std.testing.expect(saw_db >= -0.01 and saw_db < 0.75);
        try std.testing.expectApproxEqAbs(saw_db, -sine_db, 0.01);
    }
    // 18 dB at the top of the control.
    try std.testing.expectApproxEqRel(@as(f32, 8.0), FilterDrive.at(1.0, .svf).gain, 1e-5);
    // A type with a saturation of its own gets back what that takes on top.
    try std.testing.expectApproxEqRel(@as(f32, 1.91), 20.0 * @log10(FilterDrive.at(1.0, .k35).back / FilterDrive.at(1.0, .svf).back), 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), FilterDrive.at(0.0, .k35).back, 1e-6);
}

test "filter: diode, K35 and Sallen-Key follow the cutoff within the block and track the key (#529)" {
    // A saw under a cutoff that rises from 200 Hz to 8 kHz within the block:
    // followed sample by sample the first quarter is darker than under the
    // value at the end of the block, as the filters had it.
    var saw: [BLOCK_SIZE]f32 = undefined;
    var phase: f32 = 0;
    for (&saw) |*x| {
        x.* = 2.0 * phase - 1.0;
        phase += 220.0 / 48000.0;
        if (phase >= 1.0) phase -= 1.0;
    }
    var sweep: [BLOCK_SIZE]f32 = undefined;
    for (&sweep, 0..) |*c, i| c.* = 200.0 * std.math.pow(f32, 40.0, @as(f32, @floatFromInt(i)) / (BLOCK_SIZE - 1));
    const reso = [_]f32{0.3} ** BLOCK_SIZE;
    for ([_]voice.FilterAlgorithm{ .diode, .k35, .sallen_key }) |algo| {
        var moving_out: [BLOCK_SIZE]f32 = undefined;
        var block_out: [BLOCK_SIZE]f32 = undefined;
        var state_a = [_]f64{0} ** 16;
        var state_b = [_]f64{0} ** 16;
        run_stepless_filter(algo, &saw, &moving_out, &state_a, &sweep, &reso, 1.0, true, 48000.0);
        run_stepless_filter(algo, &saw, &block_out, &state_b, &sweep, &reso, 1.0, false, 48000.0);
        var e_moving: f64 = 0;
        var e_block: f64 = 0;
        for (moving_out[1..32], moving_out[0..31], block_out[1..32], block_out[0..31]) |m, m0, b, b0| {
            e_moving += (m - m0) * (m - m0); // the highs: the change from sample to sample
            e_block += (b - b0) * (b - b0);
        }
        // An octave of key tracking lifts the cutoff an octave.
        var tracked: [BLOCK_SIZE]f32 = undefined;
        var state_c = [_]f64{0} ** 16;
        const low = [_]f32{400.0} ** BLOCK_SIZE;
        run_stepless_filter(algo, &saw, &tracked, &state_c, &low, &reso, 2.0, false, 48000.0);
        var state_d = [_]f64{0} ** 16;
        const high = [_]f32{800.0} ** BLOCK_SIZE;
        run_stepless_filter(algo, &saw, &block_out, &state_d, &high, &reso, 1.0, false, 48000.0);
        std.debug.print("\n    [#529] {s}: highs in the first quarter, followed {e:.2}, end of block {e:.2}\n", .{ @tagName(algo), e_moving, e_block });
        try std.testing.expect(e_moving < 0.5 * e_block);
        try std.testing.expectEqualSlices(f32, &block_out, &tracked);
    }
}

test "filter 2: serial, parallel and split as the routing says, its drive works, its cutoff glides (#529)" {
    // One saw at 220 Hz (a mono voice): filter 1 low pass at 500 Hz keeps the
    // fundamental, filter 2 high pass at 1 kHz keeps the eighth overtone
    // (1760 Hz). In series both go; beside each other both stay; in split
    // the left has the low, the right the high.
    const Got = struct { l_low: f64, l_high: f64, r_low: f64, r_high: f64 };
    var got: [3]Got = undefined;
    for (0..3) |routing| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, 1.0); // saw
        eng.param_state.set_param(.filter_cutoff, 500.0);
        eng.param_state.set_param(.filter_resonance, 0.0);
        eng.param_state.set_param(.filter2_type, 2.0); // HP
        eng.param_state.set_param(.filter2_cutoff, 1000.0);
        eng.param_state.set_param(.filter2_resonance, 0.0);
        eng.param_state.set_param(.filter_routing, @floatFromInt(routing));
        eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 }); // A3, 220 Hz
        var left: [24 * BLOCK_SIZE]f32 = undefined;
        var right: [24 * BLOCK_SIZE]f32 = undefined;
        for (0..24) |b| eng.process(left[b * BLOCK_SIZE ..][0..BLOCK_SIZE], right[b * BLOCK_SIZE ..][0..BLOCK_SIZE], BLOCK_SIZE);
        const sr: f64 = eng.sample_rate;
        const l = left[8 * BLOCK_SIZE ..];
        const r = right[8 * BLOCK_SIZE ..];
        got[routing] = .{ .l_low = tone_power(l, 220.0, sr), .l_high = tone_power(l, 1760.0, sr), .r_low = tone_power(r, 220.0, sr), .r_high = tone_power(r, 1760.0, sr) };
        const g = got[routing];
        std.debug.print("\n    [#529] filter 2 routing {d}: left 220/1760 Hz {e:.2}/{e:.2}, right {e:.2}/{e:.2}\n", .{ routing, g.l_low, g.l_high, g.r_low, g.r_high });
    }
    const serial = got[0];
    const parallel = got[1];
    const split = got[2];
    try std.testing.expect(parallel.l_low > 10.0 * serial.l_low);
    try std.testing.expect(parallel.l_high > 10.0 * serial.l_high);
    try std.testing.expect(split.l_low > 100.0 * split.l_high);
    try std.testing.expect(split.r_high > 3.0 * split.r_low);

    // Drive of filter 2 changes the sound; a new cutoff glides within the block.
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 1.0);
    eng.param_state.set_param(.filter_cutoff, 20000.0);
    eng.param_state.set_param(.filter2_type, 1.0); // LP
    eng.param_state.set_param(.filter2_cutoff, 3000.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
    var clean_l: [8 * BLOCK_SIZE]f32 = undefined;
    var clean_r: [8 * BLOCK_SIZE]f32 = undefined;
    for (0..8) |b| eng.process(clean_l[b * BLOCK_SIZE ..][0..BLOCK_SIZE], clean_r[b * BLOCK_SIZE ..][0..BLOCK_SIZE], BLOCK_SIZE);
    eng.param_state.set_param(.filter2_drive, 1.0);
    eng.param_state.set_param(.filter2_cutoff, 300.0);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    const pb = &eng.part_at(0).part_block;
    const g_first = pb.f2_coeffs_buf[0].g;
    const g_last = pb.f2_coeffs_buf[BLOCK_SIZE - 1].g;
    std.debug.print("\n    [#529] filter 2 cutoff 3000 -> 300 Hz: g {d:.4} at the first sample, {d:.4} at the last; drive {d:.3} -> {d:.3}\n", .{ g_first, g_last, pb.f2_drive_buf[0], pb.f2_drive_buf[BLOCK_SIZE - 1] });
    try std.testing.expect(g_first > g_last); // falling sample by sample
    try std.testing.expect(g_last > filter.make_coeffs(300.0, 0.0, eng.sample_rate).g); // not there yet: it glides
    try std.testing.expect(pb.f2_drive_buf[BLOCK_SIZE - 1] > pb.f2_drive_buf[0]);
}

test "filter: the right of a stereo voice goes through its own filter, for the comb, formant, phaser, diode, K35 and Sallen-Key (#529)" {
    // Oscillator 1 at 220 Hz all left, oscillator 2 an octave up all right:
    // the right must hold 440 Hz. These six copied the left to the right,
    // and the right held 220 Hz.
    const types = [_]struct { value: f64, name: []const u8 }{
        .{ .value = 2.0, .name = "comb" },
        .{ .value = 3.0, .name = "formant" },
        .{ .value = 4.0, .name = "phaser" },
        .{ .value = 5.0, .name = "diode" },
        .{ .value = 6.0, .name = "K35" },
        .{ .value = 7.0, .name = "Sallen-Key" },
    };
    for (types) |t| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.osc1_engine, 0.0); // sine
        eng.param_state.set_param(.osc1_level, 0.5);
        eng.param_state.set_param(.osc1_pan, -1.0);
        eng.param_state.set_param(.osc2_engine, 0.0);
        eng.param_state.set_param(.osc2_level, 0.5);
        eng.param_state.set_param(.osc2_pan, 1.0);
        eng.param_state.set_param(.osc2_octave, 1.0);
        eng.param_state.set_param(.filter_type, t.value);
        eng.param_state.set_param(.filter_cutoff, 3000.0);
        eng.param_state.set_param(.filter_resonance, 0.2);
        eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 }); // A3, 220 Hz
        var left: [16 * BLOCK_SIZE]f32 = undefined;
        var right: [16 * BLOCK_SIZE]f32 = undefined;
        for (0..16) |b| eng.process(left[b * BLOCK_SIZE ..][0..BLOCK_SIZE], right[b * BLOCK_SIZE ..][0..BLOCK_SIZE], BLOCK_SIZE);
        const sr: f64 = eng.sample_rate;
        const l = left[4 * BLOCK_SIZE ..];
        const r = right[4 * BLOCK_SIZE ..];
        const l_low = tone_power(l, 220.0, sr);
        const l_high = tone_power(l, 440.0, sr);
        const r_low = tone_power(r, 220.0, sr);
        const r_high = tone_power(r, 440.0, sr);
        std.debug.print("\n[#529] {s}: left 220/440 Hz {e:.2}/{e:.2}, right {e:.2}/{e:.2}\n", .{ t.name, l_low, l_high, r_low, r_high });
        try std.testing.expect(l_low > 10.0 * l_high);
        try std.testing.expect(r_high > 10.0 * r_low);
    }
}

test "filter bypass: switching it makes no step" {
    // A sine through a low pass far below it: filtered and unfiltered differ
    // by 20 dB and in phase, so a hard switch would jump by a good part of
    // the amplitude. The steepest step of the sine itself is the yardstick.
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 0.0); // sine
    eng.param_state.set_param(.filter_cutoff, 150.0);
    eng.handle_midi_event(&[_]u8{ 0x90, 81, 110 }); // 880 Hz

    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var previous: f32 = 0.0;
    var steepest_plain: f32 = 0.0;
    var steepest_switching: f32 = 0.0;
    var loudest_plain: f32 = 0.0;
    var loudest_filtered: f32 = 0.0;
    for (0..200) |block| {
        if (block == 40) eng.param_state.set_param(.filter_bypass, 1.0);
        if (block == 120) eng.param_state.set_param(.filter_bypass, 0.0);
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (out_l) |value| {
            const step = @abs(value - previous);
            previous = value;
            if (block >= 30 and block < 40) loudest_filtered = @max(loudest_filtered, @abs(value));
            if (block >= 60 and block < 120) {
                steepest_plain = @max(steepest_plain, step);
                loudest_plain = @max(loudest_plain, @abs(value));
            }
            if ((block >= 40 and block < 46) or (block >= 120 and block < 126)) steepest_switching = @max(steepest_switching, step);
        }
    }
    std.debug.print("\n[WP-191] filter bypass on a sine: peak {d:.3} filtered, {d:.3} plain; steepest step {d:.4} while switching, {d:.4} of the plain sine\n", .{ loudest_filtered, loudest_plain, steepest_switching, steepest_plain });
    try std.testing.expect(loudest_plain > 5.0 * loudest_filtered);
    try std.testing.expect(steepest_switching <= steepest_plain * 1.05);
    try std.testing.expectEqual(@as(f32, 1.0), eng.part_at(0).filter_mix);
}

test "filter bypass: switched at rest, the next note starts without a fade" {
    const settled = try create_test_engine();
    defer destroy_test_engine(settled);
    const switched = try create_test_engine();
    defer destroy_test_engine(switched);
    settled.param_state.set_param(.filter_bypass, 1.0);
    const engines = [_]*Engine{ settled, switched };
    var out_l: [2][BLOCK_SIZE]f32 = undefined;
    var out_r: [2][BLOCK_SIZE]f32 = undefined;
    for (engines) |eng| eng.handle_midi_event(&[_]u8{ 0x90, 50, 100 });
    for (0..400) |block| {
        if (block == 30) for (engines) |eng| eng.handle_midi_event(&[_]u8{ 0x80, 50, 0 });
        if (block == 300) switched.param_state.set_param(.filter_bypass, 1.0);
        for (engines, 0..) |eng, index| eng.process(&out_l[index], &out_r[index], BLOCK_SIZE);
    }
    try std.testing.expect(switched.last_block_idle);
    for (engines) |eng| eng.handle_midi_event(&[_]u8{ 0x90, 57, 100 });
    var energy: f64 = 0.0;
    for (0..20) |_| {
        for (engines, 0..) |eng, index| eng.process(&out_l[index], &out_r[index], BLOCK_SIZE);
        try std.testing.expectEqualSlices(f32, &out_l[0], &out_l[1]);
        try std.testing.expectEqualSlices(f32, &out_r[0], &out_r[1]);
        for (out_l[0]) |v| energy += @as(f64, v) * v;
    }
    try std.testing.expect(energy > 1.0);
}

test "comb filter: morph sets the damping of the loop" {
    // The filter suite sets the damping with morph (14-CombChar). The engine
    // read it from drive, so the two recordings of that test were identical.
    // What the damping does to the sound is measured in comb_filter.zig.
    var metallic: [BLOCK_SIZE * 8]f32 = undefined;
    var damped: [BLOCK_SIZE * 8]f32 = undefined;
    try render_comb_noise(440.0, 0.2, &metallic);
    try render_comb_noise(440.0, 0.8, &damped);
    const diff = signal_diff_rms(&metallic, &damped);
    std.debug.print("\n[WP-032] comb in the engine, rms difference between morph 0.2 and 0.8: {d:.4}\n", .{diff});
    try std.testing.expect(diff > 0.01);
}

test "comb filter: the cutoff is not rounded to whole samples" {
    // 48000 / 3100 and 48000 / 3200 both gave a delay of 15 samples: the two
    // settings were the same filter.
    var at_3100: [BLOCK_SIZE * 8]f32 = undefined;
    var at_3200: [BLOCK_SIZE * 8]f32 = undefined;
    try render_comb_noise(3100.0, 0.0, &at_3100);
    try render_comb_noise(3200.0, 0.0, &at_3200);
    try std.testing.expect(signal_diff_rms(&at_3100, &at_3200) > 0.001);
}

test "static filter parameters give the same output as per-sample parameters" {
    // SVF and ladder, with a settled and with a moving cutoff.
    inline for (.{ 0.0, 1.0 }) |filter_type| {
        const fast = try create_test_engine();
        defer destroy_test_engine(fast);
        const reference = try create_test_engine();
        defer destroy_test_engine(reference);
        reference.force_per_sample_filter_params = true;

        for ([_]*Engine{ fast, reference }) |eng| {
            eng.param_state.set_param(.osc1_engine, 1.0);
            eng.param_state.set_param(.filter_type, filter_type);
            eng.param_state.set_param(.filter_cutoff, 1800.0);
            eng.param_state.set_param(.filter_resonance, 0.4);
            eng.handle_midi_event(&[_]u8{ 0x90, 57, 110 });
        }
        var fast_l: [BLOCK_SIZE]f32 = undefined;
        var fast_r: [BLOCK_SIZE]f32 = undefined;
        var ref_l: [BLOCK_SIZE]f32 = undefined;
        var ref_r: [BLOCK_SIZE]f32 = undefined;
        var static_blocks: usize = 0;
        for (0..400) |block| {
            if (block == 250) {
                // Move the cutoff: the smoother leaves its fixed point.
                fast.param_state.set_param(.filter_cutoff, 5200.0);
                reference.param_state.set_param(.filter_cutoff, 5200.0);
            }
            if (fast.part_at(0).cutoff_smoother.is_settled()) static_blocks += 1;
            fast.process(&fast_l, &fast_r, BLOCK_SIZE);
            reference.process(&ref_l, &ref_r, BLOCK_SIZE);
            for (0..BLOCK_SIZE) |i| {
                try std.testing.expectEqual(ref_l[i], fast_l[i]);
                try std.testing.expectEqual(ref_r[i], fast_r[i]);
            }
        }
        // Both paths were exercised.
        try std.testing.expect(static_blocks > 100 and static_blocks < 400);
    }
}

/// The largest fourth difference of a signal: a jump of height d shows as up
/// to 6 d, a tone at 3 kHz as about 2 % of its amplitude.
fn largest_fourth_difference(x: []const f32) f32 {
    var worst: f32 = 0.0;
    var i: usize = 4;
    while (i < x.len) : (i += 1) {
        const d = x[i] - 4.0 * x[i - 1] + 6.0 * x[i - 2] - 4.0 * x[i - 3] + x[i - 4];
        worst = @max(worst, @abs(d));
    }
    return worst;
}

/// A sine chord through the filter, its type changed every `every` blocks
/// through all eight (or held at `held`); the left output after the attack.
fn render_filter_switches(every: usize, held: ?f64, out: []f32) !void {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 0.0); // sine
    eng.param_state.set_param(.filter_cutoff, 1500.0);
    eng.param_state.set_param(.filter_resonance, 0.4);
    eng.param_state.set_param(.filter_type, held orelse 0.0);
    for ([_]u8{ 48, 55, 60, 64, 67 }) |n| eng.handle_midi_event(&[_]u8{ 0x90, n, 90 });
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (0..40) |_| eng.process(&l, &r, BLOCK_SIZE); // past the attack
    var block: usize = 0;
    while (block * BLOCK_SIZE < out.len) : (block += 1) {
        if (held == null and block % every == 0) {
            eng.param_state.set_param(.filter_type, @floatFromInt((block / every) % 8));
        }
        eng.process(&l, &r, BLOCK_SIZE);
        @memcpy(out[block * BLOCK_SIZE ..][0..BLOCK_SIZE], &l);
    }
}

test "filter: a change of type fades, the switch stands out no more than the types do (#539)" {
    // The types share their state, and a new type took the old one's state
    // for its own: S3-FilterSwitch heard 30 clicks in 40 switches, the
    // loudest 3 dB under the signal. The type that was now runs on in a copy
    // of its state, the new one starts at rest, and the two are crossfaded
    // over FILTER_FADE_S.
    var held_worst: f32 = 0.0;
    var buf: [BLOCK_SIZE * 64]f32 = undefined;
    for (0..8) |kind| {
        try render_filter_switches(4, @floatFromInt(kind), &buf);
        held_worst = @max(held_worst, largest_fourth_difference(&buf));
    }
    try render_filter_switches(4, null, &buf);
    const switched_worst = largest_fourth_difference(&buf);
    std.debug.print("\n[#539] fourth difference: switching every 4 blocks {d:.5}, the types held {d:.5}", .{ switched_worst, held_worst });
    try std.testing.expect(held_worst > 0.0);
    try std.testing.expect(switched_worst <= 1.5 * held_worst);
}

/// The sound of render_arrangements.
const Held = struct { name: []const u8, oscillators: usize, unison: bool = false, place: f64 = 0.0, drive: f64 = 0.0, every: usize = 24 };

/// A held chord of sines through both filters while filter 2 goes from one
/// `[type, routing, bypass]` to the next, all pairs of them one after the
/// other, so many blocks each (or held at `held`): left and right.
fn render_arrangements(sound: Held, ways: []const [3]f64, held: ?usize, left: []f32, right: []f32) !void {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    const ps = &eng.param_state;
    ps.set_param(.osc1_engine, 0.0);
    if (sound.oscillators > 1) {
        ps.set_param(.osc2_engine, 0.0);
        ps.set_param(.osc2_level, 0.5);
        ps.set_param(.osc2_octave, 1.0);
    }
    if (sound.unison) {
        ps.set_param(.osc1_uni_count, 3.0);
        ps.set_param(.osc1_uni_spread, 1.0);
    }
    if (sound.place != 0.0) {
        // The velocity onto the place.
        for ([_]f64{ 4.0, 4.0, sound.place }, param.MOD_MATRIX_BASE..) |value, id| ps.set_param(@enumFromInt(id), value);
    }
    ps.set_param(.filter_cutoff, 1500.0);
    ps.set_param(.filter_resonance, 0.4);
    ps.set_param(.filter2_cutoff, 500.0);
    ps.set_param(.filter2_resonance, 0.4);
    ps.set_param(.filter_drive, sound.drive);
    ps.set_param(.filter2_drive, sound.drive);
    const set = struct {
        fn set(state: anytype, way: [3]f64) void {
            state.set_param(.filter2_type, way[0]);
            state.set_param(.filter_routing, way[1]);
            state.set_param(.filter_bypass, way[2]);
        }
    }.set;
    set(ps, ways[held orelse 0]);
    for ([_]u8{ 48, 55, 60, 64, 67 }) |n| eng.handle_midi_event(&[_]u8{ 0x90, n, 90 });
    for (0..40) |_| eng.process(left[0..BLOCK_SIZE], right[0..BLOCK_SIZE], BLOCK_SIZE); // past the attack
    // 0 1 0 2 0 3 .. 1 2 1 3 ..: every pair, there and back.
    var at: usize = 0;
    for (0..ways.len) |from| for (from + 1..ways.len) |to| for ([_]usize{ from, to }) |way| {
        if (held == null) set(ps, ways[way]);
        for (0..sound.every) |_| {
            eng.process(left[at..][0..BLOCK_SIZE], right[at..][0..BLOCK_SIZE], BLOCK_SIZE);
            at += BLOCK_SIZE;
        }
    };
    try std.testing.expectEqual(left.len, at);
}

test "filter 2: switched on, off, to another type or place under a held chord, it stands out no more than the places do" {
    // It changed at the edge of a block, and what came in took a state from
    // whenever it last ran. Now the two fade, as the types of filter 1 do,
    // and the same two measures hold them: the fourth difference of the
    // sound at most half more than that of the roughest place held, and no
    // burst above 6 kHz.
    const alloc = std.testing.allocator;
    const ways = [_][3]f64{ .{ 0.0, 0.0, 0.0 }, .{ 1.0, 0.0, 0.0 }, .{ 2.0, 0.0, 0.0 }, .{ 2.0, 1.0, 0.0 }, .{ 2.0, 2.0, 0.0 }, .{ 3.0, 2.0, 0.0 }, .{ 2.0, 2.0, 1.0 } };
    const most = ways.len * (ways.len - 1) * 24 * BLOCK_SIZE;
    const room = try alloc.alloc(f32, 2 * most);
    defer alloc.free(room);
    for ([_]Held{
        .{ .name = "one oscillator", .oscillators = 1 },
        .{ .name = "two oscillators", .oscillators = 2 },
        .{ .name = "two oscillators off the center", .oscillators = 2, .place = 0.6 },
        .{ .name = "a unison of three", .oscillators = 1, .unison = true },
        // Both driven: the clipper in front of filter 2, and the blocker of
        // the offset behind them.
        .{ .name = "two oscillators, both filters driven", .oscillators = 2, .drive = 0.5 },
        // Out of a bypass the place before it faded out, though it had not
        // been heard, and into one the next faded in: 50 dB under the sound
        // on the right, from a split nobody had asked to hear.
        .{ .name = "two oscillators, both filters driven harder", .oscillators = 2, .drive = 0.75 },
        // Faster than the 8 ms of a fade: what comes during one waits for its
        // end. A bypass called back on its way turned round there: 0.0045,
        // where the places held have 0.0001.
        .{ .name = "two oscillators, changed every 2 blocks", .oscillators = 2, .every = 2 },
        // Not judged: the same with both filters driven. Filter 1 alone into
        // filter 2 has highs of its own then, up to 0.00251 in a millisecond
        // above 6 kHz where the other places have 0.00009, and is heard for
        // 10 ms at a time: the count takes it for a burst, and a step of 1 %
        // of the peak (0.0005 there) lies under it.
        .{ .name = "a unison of three, changed every 2 blocks", .oscillators = 1, .unison = true, .every = 2 },
    }) |sound| {
        const frames = ways.len * (ways.len - 1) * sound.every * BLOCK_SIZE;
        const left = room[0..frames];
        const right = room[most..][0..frames];
        var roughest: f32 = 0.0;
        for (0..ways.len) |way| {
            try render_arrangements(sound, &ways, way, left, right);
            const rough = @max(largest_fourth_difference(left), largest_fourth_difference(right));
            try std.testing.expect(rough > 0.0);
            roughest = @max(roughest, rough);
        }
        try render_arrangements(sound, &ways, null, left, right);
        const switched = [2]f32{ largest_fourth_difference(left), largest_fourth_difference(right) };
        var bursts = [2]usize{ 0, 0 };
        var at: [64]usize = undefined;
        var under: [64]f64 = undefined;
        for ([_][]const f32{ left, right }, &bursts) |side, *count| count.* = try hf_bursts_of(side, 48_000.0, 60.0, &at, &under);
        std.debug.print("\n  filter 2, {s}, {d} changes: fourth difference {d:.6} left, {d:.6} right, the places held {d:.6}; bursts above 6 kHz {d} left, {d} right\n", .{ sound.name, ways.len * (ways.len - 1), switched[0], switched[1], roughest, bursts[0], bursts[1] });
        try std.testing.expect(@max(switched[0], switched[1]) <= 1.5 * roughest);
        try std.testing.expectEqual([2]usize{ 0, 0 }, bursts);
    }
}

test "filter 2: it changes in the very block in which a drive leaves 0, without a step or a corner" {
    // With the first drive the layer's blocker of the offset wakes
    // (driven_offset.zig), over the same samples in which the arrangement
    // begins to fade. Every way from one arrangement to another, each in an
    // engine of its own: it wakes once under a held note.
    const ways = [_][3]f64{ .{ 0.0, 0.0, 0.0 }, .{ 1.0, 0.0, 0.0 }, .{ 2.0, 1.0, 0.0 }, .{ 2.0, 2.0, 0.0 }, .{ 2.0, 2.0, 1.0 } };
    var worst: f32 = 0.0;
    for ([_]param.ParamID{ .filter_drive, .filter2_drive }) |control| for (ways) |from| for (ways) |to| {
        if (std.meta.eql(from, to)) continue;
        // The drive alone, the change alone, and both at once.
        var rough: [3]f32 = undefined;
        for (&rough, [_][2]bool{ .{ true, false }, .{ false, true }, .{ true, true } }) |*got, does| {
            const eng = try create_test_engine();
            defer destroy_test_engine(eng);
            const ps = &eng.param_state;
            ps.set_param(.osc1_engine, 0.0);
            ps.set_param(.filter_cutoff, 1500.0);
            ps.set_param(.filter2_cutoff, 900.0);
            const set = struct {
                fn set(state: anytype, way: [3]f64) void {
                    state.set_param(.filter2_type, way[0]);
                    state.set_param(.filter_routing, way[1]);
                    state.set_param(.filter_bypass, way[2]);
                }
            }.set;
            set(ps, from);
            eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
            var sound: [2][40 * BLOCK_SIZE]f32 = undefined;
            for (0..60) |_| eng.process(sound[0][0..BLOCK_SIZE], sound[1][0..BLOCK_SIZE], BLOCK_SIZE);
            for (0..40) |b| {
                if (b == 4 and does[0]) ps.set_param(control, 0.01);
                if (b == 4 and does[1]) set(ps, to);
                eng.process(sound[0][b * BLOCK_SIZE ..][0..BLOCK_SIZE], sound[1][b * BLOCK_SIZE ..][0..BLOCK_SIZE], BLOCK_SIZE);
            }
            got.* = @max(largest_fourth_difference(&sound[0]), largest_fourth_difference(&sound[1]));
        }
        if (rough[2] > worst) std.debug.print("\n  {s}, from {d:.0} {d:.0} {d:.0} to {d:.0} {d:.0} {d:.0}: fourth difference {d:.8} with the drive alone, {d:.8} with the change alone, {d:.8} with both", .{ @tagName(control), from[0], from[1], from[2], to[0], to[1], to[2], rough[0], rough[1], rough[2] });
        worst = @max(worst, rough[2]);
    };
    // Where the two fall together they add: 5.4e-6 at most. With the corner
    // of the blocker there from one sample to the next it was 1.6e-4. The
    // sine's peak is about 0.2, so 1e-5 is a step 96 dB under it (3.3e-6),
    // or a corner 63 dB under its steepest slope.
    std.debug.print("\n  both at once at most {d:.8}\n", .{worst});
    try std.testing.expect(worst > 0.0 and worst <= 1e-5);
}

test "filter 2: switched on while nothing sounds, the note after it begins where its controls stand" {
    // Its cutoff was turned while it was off, and nothing followed it there:
    // the first note swept from the old value to the new. (With a reverb in
    // the chain, which never rests: an engine at rest puts every value in its
    // place.)
    var sound: [2][16 * BLOCK_SIZE]f32 = undefined;
    for (&sound, [_]bool{ false, true }) |*out, turned| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        const ps = &eng.param_state;
        ps.set_param(.osc1_engine, 1.0);
        ps.set_param(.filter_cutoff, 20_000.0);
        ps.set_param(.fx_reverb_mix, 0.2);
        ps.set_param(.filter2_resonance, 0.5);
        ps.set_param(.filter2_cutoff, if (turned) 200.0 else 4000.0);
        ps.set_param(.filter2_type, if (turned) 0.0 else 1.0);
        var left: [BLOCK_SIZE]f32 = undefined;
        var right: [BLOCK_SIZE]f32 = undefined;
        for (0..40) |b| {
            if (b == 20) ps.set_param(.filter2_cutoff, 4000.0);
            if (b == 30) ps.set_param(.filter2_type, 1.0);
            eng.process(&left, &right, BLOCK_SIZE);
        }
        eng.handle_midi_event(&[_]u8{ 0x90, 48, 100 });
        for (0..16) |b| eng.process(out[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &right, BLOCK_SIZE);
    }
    var apart: f32 = 0.0;
    var peak: f32 = 0.0;
    for (sound[0], sound[1]) |a, b| {
        apart = @max(apart, @abs(a - b));
        peak = @max(peak, @abs(a));
    }
    std.debug.print("\n  filter 2 switched on in silence: {d:.6} from the note of one that was on all along, peak {d:.4}\n", .{ apart, peak });
    try std.testing.expect(peak > 0.05);
    try std.testing.expectEqual(@as(f32, 0.0), apart);
}

/// A sixth-order Butterworth high-pass at `hz` (three biquads), forward
/// over `x` into `out`: the high-pass of the stress suite's `hf_bursts`.
fn butterworth_highpass6(x: []const f32, out: []f64, hz: f64, sr: f64) void {
    for (x, out) |v, *o| o.* = v;
    for ([_]f64{ 0.5176380902, 0.7071067812, 1.9318516526 }) |q| {
        const w0 = 2.0 * std.math.pi * hz / sr;
        const cw = @cos(w0);
        const alpha = @sin(w0) / (2.0 * q);
        const a0 = 1.0 + alpha;
        const b0 = (1.0 + cw) / 2.0 / a0;
        const b1 = -(1.0 + cw) / a0;
        const a1 = -2.0 * cw / a0;
        const a2 = (1.0 - alpha) / a0;
        var x1: f64 = 0.0;
        var x2: f64 = 0.0;
        var y1: f64 = 0.0;
        var y2: f64 = 0.0;
        for (out) |*v| {
            const y = b0 * v.* + b1 * x1 + b0 * x2 - a1 * y1 - a2 * y2;
            x2 = x1;
            x1 = v.*;
            y2 = y1;
            y1 = y;
            v.* = y;
        }
    }
}

fn median_of(values: []const f64) f64 {
    var sorted: [32]f64 = undefined;
    const n = @min(values.len, sorted.len);
    @memcpy(sorted[0..n], values[0..n]);
    std.mem.sort(f64, sorted[0..n], {}, std.sort.asc(f64));
    return if (n % 2 == 1) sorted[n / 2] else 0.5 * (sorted[n / 2 - 1] + sorted[n / 2]);
}

/// The bursts the stress suite's `hf_bursts` hears (#538, A11): each 1 ms
/// window of the signal above 6 kHz against the larger median of the 20 ms
/// before and after it, two windows left out next to it; a burst stands
/// 20 dB above that and no more than `under_db` under the signal (the
/// suite: 60). Writes the window of each burst's start into `at` and the dB
/// it lies under the signal into `under`; returns how many there are.
fn hf_bursts_of(x: []const f32, sr: f64, under_db: f64, at: []usize, under: []f64) !usize {
    const alloc = std.testing.allocator;
    const hp = try alloc.alloc(f64, x.len);
    defer alloc.free(hp);
    butterworth_highpass6(x, hp, 6000.0, sr);
    const win: usize = @intFromFloat(@round(sr / 1000.0));
    const n = x.len / win;
    const env = try alloc.alloc(f64, n);
    defer alloc.free(env);
    for (env, 0..) |*e, w| {
        var sum: f64 = 0.0;
        for (hp[w * win ..][0..win]) |v| sum += v * v;
        e.* = @sqrt(sum / @as(f64, @floatFromInt(win)) + 1e-30);
    }
    var power: f64 = 0.0;
    for (x) |v| power += @as(f64, v) * v;
    const sig_rms = @sqrt(power / @as(f64, @floatFromInt(x.len)) + 1e-30);
    const floor = sig_rms * std.math.pow(f64, 10.0, -under_db / 20.0);
    const ctx: usize = 20;
    const gap: usize = 2;
    var count: usize = 0;
    var peak: f64 = 0.0;
    var i: usize = ctx + gap;
    while (i + ctx + gap < n) : (i += 1) {
        const context = @max(median_of(env[i - gap - ctx .. i - gap]), median_of(env[i + gap + 1 ..][0..ctx]));
        const hot = env[i] > floor and env[i] > 10.0 * context;
        if (hot) {
            if (peak == 0.0 and count < at.len) at[count] = i;
            peak = @max(peak, env[i]);
        } else if (peak > 0.0) {
            if (count < under.len) under[count] = 20.0 * @log10(sig_rms / peak);
            count += 1;
            peak = 0.0;
        }
    }
    if (peak > 0.0) {
        if (count < under.len) under[count] = 20.0 * @log10(sig_rms / peak);
        count += 1;
    }
    return count;
}

test "filter: forty changes of type at the pace of S3-FilterSwitch leave no burst above 6 kHz that its detector hears (#539)" {
    // The suite switches every 50 ms through all eight types under a sine
    // chord and hears with `hf_bursts`. With a straight crossfade it heard
    // 3 bursts in 40 switches, the loudest 54 dB under the signal, where
    // the fourth difference above saw nothing; here they lay just under its
    // 60 dB, so the engine is held 20 dB under the suite's bound.
    const under_db = 80.0;
    const every: usize = 17; // 50 ms of 128-sample blocks at 44.1 kHz
    const alloc = std.testing.allocator;
    const buf = try alloc.alloc(f32, BLOCK_SIZE * every * 42);
    defer alloc.free(buf);
    var at: [64]usize = undefined;
    var under: [64]f64 = undefined;
    for (0..8) |kind| {
        try render_filter_switches(every, @floatFromInt(kind), buf);
        const held = try hf_bursts_of(buf, 44100.0, under_db, &at, &under);
        if (held != 0) std.debug.print("\n[#539] type {d} held: {d} bursts, the first {d:.1} dB under the signal", .{ kind, held, under[0] });
        try std.testing.expectEqual(@as(usize, 0), held);
    }
    try render_filter_switches(every, null, buf);
    const count = try hf_bursts_of(buf, 44100.0, under_db, &at, &under);
    for (at[0..@min(count, at.len)], under[0..@min(count, under.len)]) |w, db| {
        // The switch it follows: windows of 1 ms, a switch every `every` blocks.
        const switch_n = (w * 44 + 22) / (every * BLOCK_SIZE);
        std.debug.print("\n[#539] burst at {d} ms, after switch {d} (type {d} -> {d}), {d:.1} dB under the signal", .{ w, switch_n, (switch_n + 7) % 8, switch_n % 8, db });
    }
    std.debug.print("\n[#539] {d} bursts in {d} switches\n", .{ count, buf.len / (every * BLOCK_SIZE) });
    try std.testing.expectEqual(@as(usize, 0), count);
}

test "filter: a voice that comes to a fade on its way hears nothing of an older one" {
    // The filters change under a held note, and within the 8 ms of the fade a
    // second note begins, or the filters come back out of a bypass. What the
    // fades of the notes before left in the voices is put there by hand: 0.5
    // in every place. It must not be heard, in filter 1 nor in filter 2.
    const Way = enum { note, bypass };
    var clean = true;
    for ([_]Way{ .note, .bypass }) |way| {
        var takes: [2][16 * BLOCK_SIZE]f32 = undefined;
        for (&takes, [_]f64{ 0.0, 0.5 }) |*take, left_over| {
            const eng = try create_test_engine();
            defer destroy_test_engine(eng);
            const ps = &eng.param_state;
            ps.set_param(.filter_cutoff, 800.0);
            ps.set_param(.filter_resonance, 0.6);
            ps.set_param(.filter2_type, 1.0);
            ps.set_param(.filter2_cutoff, 900.0);
            ps.set_param(.filter2_resonance, 0.6);
            if (way == .bypass) ps.set_param(.filter_bypass, 1.0);
            eng.handle_midi_event(&[_]u8{ 0x90, 48, 100 });
            var l: [BLOCK_SIZE]f32 = undefined;
            var r: [BLOCK_SIZE]f32 = undefined;
            for (0..40) |_| eng.process(&l, &r, BLOCK_SIZE);
            for (&eng.flt_fade_state, &eng.flt_fade_state_r, &eng.two_fades.state) |*one, *one_r, *two| {
                one.* = .{left_over} ** 16;
                one_r.* = .{left_over} ** 16;
                two.* = .{.{left_over} ** 4} ** 2;
            }
            ps.set_param(.filter_type, 1.0);
            ps.set_param(.filter2_type, 2.0);
            var block: usize = 0;
            while (block < take.len / BLOCK_SIZE) : (block += 1) {
                if (block == 1) switch (way) {
                    .note => eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 }),
                    .bypass => ps.set_param(.filter_bypass, 0.0),
                };
                eng.process(&l, &r, BLOCK_SIZE);
                @memcpy(take[block * BLOCK_SIZE ..][0..BLOCK_SIZE], &l);
            }
        }
        var worst: f32 = 0.0;
        var peak: f32 = 0.0;
        for (takes[0], takes[1]) |x, y| {
            worst = @max(worst, @abs(x - y));
            peak = @max(peak, @abs(x));
        }
        std.debug.print("\n  {s} during a fade: what an older one left differs by {e:.2} of a peak {d:.3}\n", .{ @tagName(way), worst, peak });
        try std.testing.expect(peak > 0.01);
        clean = clean and worst == 0.0;
    }
    try std.testing.expect(clean);
}

test "param change affects filter" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    eng.handle_midi_event(&[_]u8{ 0x90, 69, 127 });

    // Process with default cutoff (1000 Hz)
    var out_default: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var out_r1: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    eng.process(&out_default, &out_r1, BLOCK_SIZE);

    // New engine with very low cutoff (50 Hz)
    const eng2 = try create_test_engine();
    defer destroy_test_engine(eng2);

    eng2.param_state.set_param(.filter_cutoff, 50.0);
    eng2.handle_midi_event(&[_]u8{ 0x90, 69, 127 });

    var out_low: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    var out_r2: [BLOCK_SIZE]f32 = [_]f32{0.0} ** BLOCK_SIZE;
    eng2.process(&out_low, &out_r2, BLOCK_SIZE);

    // Low cutoff should attenuate more (lower RMS)
    var rms_default: f64 = 0;
    var rms_low: f64 = 0;
    for (out_default, out_low) |d, l| {
        rms_default += @as(f64, d) * @as(f64, d);
        rms_low += @as(f64, l) * @as(f64, l);
    }
    // Default cutoff 1000 Hz should pass more energy than 50 Hz for A4 (440 Hz)
    try std.testing.expect(rms_default > rms_low);
}

test "SOTA A10: filter dispatch — SVF vs Ladder produce different output" {
    // SVF (type=0, 12dB/oct LP) vs Ladder (type=1, 24dB/oct LP)
    // Both LP, same cutoff — Ladder should be steeper (less high-freq energy).
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    eng.param_state.set_param(.osc1_engine, 1.0); // saw (rich harmonics)
    eng.param_state.set_param(.osc1_level, 1.0);
    eng.param_state.set_param(.filter_type, 1.0); // Ladder (24dB/oct)
    eng.param_state.set_param(.filter_cutoff, 1000.0);
    eng.param_state.set_param(.filter_resonance, 0.3);

    eng.handle_midi_event(&[_]u8{ 0x90, 36, 127 }); // C2

    const N = 64;
    var ladder_l: [BLOCK_SIZE * N]f32 = undefined;
    var ladder_r: [BLOCK_SIZE * N]f32 = undefined;
    generate_blocks(eng, &ladder_l, &ladder_r, N);
    const ladder_rms = rms_db(&ladder_l);

    // Same signal through SVF LP (type=0, 12dB/oct)
    const eng2 = try create_test_engine();
    defer destroy_test_engine(eng2);
    eng2.param_state.set_param(.osc1_engine, 1.0);
    eng2.param_state.set_param(.osc1_level, 1.0);
    eng2.param_state.set_param(.filter_type, 0.0); // SVF LP (12dB/oct)
    eng2.param_state.set_param(.filter_cutoff, 1000.0);
    eng2.param_state.set_param(.filter_resonance, 0.3);

    eng2.handle_midi_event(&[_]u8{ 0x90, 36, 127 });

    var svf_l: [BLOCK_SIZE * N]f32 = undefined;
    var svf_r: [BLOCK_SIZE * N]f32 = undefined;
    generate_blocks(eng2, &svf_l, &svf_r, N);
    const svf_rms = rms_db(&svf_l);

    std.debug.print("\n[SOTA A10] SVF vs Ladder at C2: SVF={d:.1}dB Ladder={d:.1}dB diff={d:.1}dB\n", .{ svf_rms, ladder_rms, svf_rms - ladder_rms });
    // Both should produce signal
    try std.testing.expect(svf_rms > -60.0);
    try std.testing.expect(ladder_rms > -60.0);
    // They should sound DIFFERENT (dispatch works)
    // Ladder has steeper slope → less total energy for rich harmonics
    // Allow small difference — what matters is they're not identical
    const diff = @abs(svf_rms - ladder_rms);
    try std.testing.expect(diff > 0.1); // Must differ by at least 0.1 dB
}

test "SOTA A11: filter 2 serial creates bandpass" {
    // F1 = LP 3kHz, F2 = HP 500Hz → serial bandpass, test with rich harmonics low note
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);

    eng.param_state.set_param(.osc1_engine, 1.0); // saw
    eng.param_state.set_param(.osc1_level, 1.0);
    // Filter 1: LP at 3kHz
    eng.param_state.set_param(.filter_type, 0.0); // LP
    eng.param_state.set_param(.filter_cutoff, 3000.0);
    eng.param_state.set_param(.filter_resonance, 0.0);
    // Filter 2: HP at 500Hz (type=2 means HP, but filter2_type: 0=off, 1=lp, 2=hp)
    eng.param_state.set_param(.filter2_type, 2.0); // HP
    eng.param_state.set_param(.filter2_cutoff, 500.0);
    eng.param_state.set_param(.filter2_resonance, 0.0);

    eng.handle_midi_event(&[_]u8{ 0x90, 36, 127 }); // C2 (65Hz) — mostly below passband

    const N = 64;
    var bp_l: [BLOCK_SIZE * N]f32 = undefined;
    var bp_r: [BLOCK_SIZE * N]f32 = undefined;
    generate_blocks(eng, &bp_l, &bp_r, N);
    const bp_rms = rms_db(&bp_l);

    // Compare with no Filter 2 (just LP)
    const eng2 = try create_test_engine();
    defer destroy_test_engine(eng2);
    eng2.param_state.set_param(.osc1_engine, 1.0);
    eng2.param_state.set_param(.osc1_level, 1.0);
    eng2.param_state.set_param(.filter_type, 0.0); // LP
    eng2.param_state.set_param(.filter_cutoff, 3000.0);
    eng2.param_state.set_param(.filter_resonance, 0.0);
    eng2.param_state.set_param(.filter2_type, 0.0); // OFF

    eng2.handle_midi_event(&[_]u8{ 0x90, 36, 127 });

    var lp_l: [BLOCK_SIZE * N]f32 = undefined;
    var lp_r: [BLOCK_SIZE * N]f32 = undefined;
    generate_blocks(eng2, &lp_l, &lp_r, N);
    const lp_rms = rms_db(&lp_l);

    std.debug.print("\n[SOTA A11] Serial BP vs LP-only at C2: BP={d:.1}dB LP={d:.1}dB diff={d:.1}dB\n", .{ bp_rms, lp_rms, lp_rms - bp_rms });
    // HP at 500Hz should significantly attenuate the 65Hz fundamental
    // LP-only should be louder by >3dB
    try std.testing.expect(lp_rms - bp_rms > 3.0);
}

/// An engine on a wave whose halves differ, what the drive makes a mean of, through a low pass at 900 Hz.
fn lopsided_engine() !*Engine {
    const eng = try create_test_engine();
    make_lopsided(&eng.param_state);
    return eng;
}

fn make_lopsided(state: *param.ParamState) void {
    for ([_]struct { param.ParamID, f64 }{
        .{ .osc1_engine, 2.0 },     .{ .osc1_level, 0.9 },         .{ .osc2_level, 0.0 },    .{ .osc3_level, 0.0 },  .{ .sub_level, 0.0 },
        .{ .osc1_warp1_mode, 4.0 }, .{ .osc1_warp1_amount, 0.35 }, .{ .drift_amount, 0.0 },  .{ .env_sustain, 1.0 }, .{ .env_release, 0.005 },
        .{ .filter_cutoff, 900.0 }, .{ .filter2_cutoff, 20000.0 }, .{ .master_volume, 1.0 },
    }) |set| state.set_param(set[0], set[1]);
}

test "filter offset: a layer at level 0, switched off while its offset dies away, comes back without it" {
    const S = struct {
        var left: [BLOCK_SIZE * 100]f32 = undefined;
        var right: [BLOCK_SIZE * 100]f32 = undefined;
    };
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    const state = eng.layer_state(1);
    make_lopsided(state);
    for ([_]struct { param.ParamID, f64 }{ .{ .filter_drive, 0.8 }, .{ .layer_level, 0.0 }, .{ .layer_on, 1.0 } }) |set| state.set_param(set[0], set[1]);
    test_support.render_bus(eng, &S.left, &S.right);
    eng.handle_midi_event(&[_]u8{ 0x90, 36, 100 });
    test_support.render_bus(eng, &S.left, &S.right);
    eng.handle_midi_event(&[_]u8{ 0x80, 36, 0 });
    const layer = &eng.parts[1];
    var blocks: usize = 0;
    // Until no voice of layer B sounds; those of layer A ring on longer.
    while (eng.voice_manager.layers_active() & 2 != 0) : (blocks += 1) {
        try std.testing.expect(blocks < 100);
        test_support.render_bus(eng, S.left[0..BLOCK_SIZE], S.right[0..BLOCK_SIZE]);
    }
    state.set_param(.layer_on, 0.0);
    blocks = 0;
    while (layer.ran) : (blocks += 1) {
        try std.testing.expect(blocks < 20);
        test_support.render_bus(eng, S.left[0..BLOCK_SIZE], S.right[0..BLOCK_SIZE]);
    }
    // It stopped on what was left.
    try std.testing.expect(layer.driven_offset.awake);
    state.set_param(.layer_on, 1.0);
    test_support.render_bus(eng, S.left[0..BLOCK_SIZE], S.right[0..BLOCK_SIZE]);
    try std.testing.expect(layer.ran and !layer.driven_offset.awake);
}

test "filter offset: a driven filter of any type leaves no offset under a note, filter 2 neither" {
    const N = 551; // 1.6 s
    const S = struct {
        var left: [BLOCK_SIZE * N]f32 = undefined;
        var right: [BLOCK_SIZE * N]f32 = undefined;
    };
    for (0..9) |run| {
        const eng = try lopsided_engine();
        defer destroy_test_engine(eng);
        if (run < 8) {
            eng.param_state.set_param(.filter_type, @floatFromInt(run));
            eng.param_state.set_param(.filter_drive, 0.5);
        } else eng.param_state.set_param(.filter2_drive, 0.8);
        // The drive and the cutoff glide to their values first.
        test_support.render_bus(eng, S.left[0 .. BLOCK_SIZE * 100], S.right[0 .. BLOCK_SIZE * 100]);
        eng.handle_midi_event(&[_]u8{ 0x90, 36, 100 });
        test_support.render_bus(eng, &S.left, &S.right);
        var sum: f64 = 0.0;
        for (S.left) |x| sum += x;
        const offset_db = 20.0 * @log10(@abs(sum / @as(f64, S.left.len)) + 1e-12);
        const sound_db = 20.0 * @log10(test_support.rms_of(&S.left) + 1e-12);
        std.debug.print("\n  {s} {d}: offset {d:.1} dBFS, sound {d:.1} dBFS", .{ if (run < 8) "filter type" else "filter 2, run", run, offset_db, sound_db });
        try std.testing.expect(sound_db > -40.0);
        try std.testing.expect(offset_db < -50.0);
    }
    std.debug.print("\n", .{});
}

test "filter offset: the bypass of a driven filter, off and on again under a held note, makes no step" {
    const N = 551; // 1.6 s
    const S = struct {
        var left: [3][BLOCK_SIZE * N]f32 = undefined;
        var right: [BLOCK_SIZE * N]f32 = undefined;
    };
    const eng = try lopsided_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.filter_drive, 0.8);
    eng.param_state.set_param(.filter_bypass, 1.0);
    test_support.render_bus(eng, S.left[0][0 .. BLOCK_SIZE * 100], S.right[0 .. BLOCK_SIZE * 100]);
    eng.handle_midi_event(&[_]u8{ 0x90, 36, 100 });
    const layer = &eng.parts[0];
    var switching: f32 = 0.0;
    var steady: f32 = 0.0;
    var last: f32 = 0.0;
    for (&S.left, [_]f64{ 1.0, 0.0, 1.0 }, 0..) |*left, bypass, part| {
        eng.param_state.set_param(.filter_bypass, bypass);
        test_support.render_bus(eng, left, &S.right);
        // It wakes when the filter comes in, and then stays while the note does.
        try std.testing.expectEqual(part > 0, layer.driven_offset.awake);
        for (left, 0..) |x, i| {
            const step = @abs(x - last);
            last = x;
            // The bypass fades within 8 ms, three blocks.
            if (part > 0 and i < 6 * BLOCK_SIZE) switching = @max(switching, step);
            if (i >= 50 * BLOCK_SIZE) steady = @max(steady, step);
        }
        try std.testing.expect(test_support.rms_of(left) > 0.01);
    }
    var sum: f64 = 0.0;
    for (S.left[1]) |x| sum += x;
    const offset_db = 20.0 * @log10(@abs(sum / @as(f64, S.left[1].len)) + 1e-12);
    std.debug.print("\nbypass under a note: steepest step {d:.5} while it switches, {d:.5} of the sound itself; offset of the driven part {d:.1} dBFS\n", .{ switching, steady, offset_db });
    try std.testing.expect(switching <= steady * 1.05);
    try std.testing.expect(offset_db < -50.0);
}

test "filter offset: behind the last voice its rest dies away before the engine rests" {
    const S = struct {
        var left: [BLOCK_SIZE * 400]f32 = undefined;
        var right: [BLOCK_SIZE * 400]f32 = undefined;
    };
    const eng = try lopsided_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.filter_drive, 0.8);
    test_support.render_bus(eng, S.left[0 .. BLOCK_SIZE * 100], S.right[0 .. BLOCK_SIZE * 100]);
    eng.handle_midi_event(&[_]u8{ 0x90, 36, 100 });
    test_support.render_bus(eng, S.left[0 .. BLOCK_SIZE * 200], S.right[0 .. BLOCK_SIZE * 200]);
    try std.testing.expect(test_support.rms_of(S.left[BLOCK_SIZE * 100 ..][0 .. BLOCK_SIZE * 100]) > 0.01);
    eng.handle_midi_event(&[_]u8{ 0x80, 36, 0 });
    test_support.render_bus(eng, &S.left, &S.right);
    // The last sample before the engine gives plain silence.
    var end = S.left.len;
    while (end > 0 and S.left[end - 1] == 0.0) end -= 1;
    std.debug.print("\nthe sound ends {d} samples after the key with {d:.9}\n", .{ end, S.left[end - 1] });
    try std.testing.expect(end < S.left.len and end > 0);
    try std.testing.expect(@abs(S.left[end - 1]) < 1e-5);
}

test "filter offset: after a reset a driven note begins as the first one did, however soon it comes" {
    const S = struct {
        var left: [BLOCK_SIZE * 200]f32 = undefined;
        var right: [BLOCK_SIZE * 200]f32 = undefined;
        var first: [BLOCK_SIZE * 200]f32 = undefined;
    };
    const eng = try lopsided_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.filter_drive, 0.8);
    test_support.render_bus(eng, &S.left, &S.right);
    eng.handle_midi_event(&[_]u8{ 0x90, 36, 100 });
    test_support.render_bus(eng, &S.first, &S.right);
    try std.testing.expect(test_support.rms_of(&S.first) > 0.01);
    eng.handle_midi_event(&[_]u8{ 0xB0, 120, 0 });
    // Until no voice sounds, and not until the rest of the offset is gone.
    var blocks: usize = 0;
    while (eng.voice_manager.any_active()) : (blocks += 1) {
        try std.testing.expect(blocks < 20);
        test_support.render_bus(eng, S.left[0..BLOCK_SIZE], S.right[0..BLOCK_SIZE]);
    }
    // Through a pointer: a debug build copies the whole layer to the stack otherwise.
    const layer = &eng.parts[0];
    try std.testing.expect(layer.driven_offset.awake);
    eng.handle_midi_event(&[_]u8{0xFF});
    eng.handle_midi_event(&[_]u8{ 0x90, 36, 100 });
    test_support.render_bus(eng, &S.left, &S.right);
    try std.testing.expectEqualSlices(f32, &S.first, &S.left);
}

test "filter offset: a host's reset leaves nothing of it ringing" {
    const S = struct {
        var left: [BLOCK_SIZE * 100]f32 = undefined;
        var right: [BLOCK_SIZE * 100]f32 = undefined;
    };
    const eng = try lopsided_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.filter_drive, 0.8);
    test_support.render_bus(eng, &S.left, &S.right);
    eng.handle_midi_event(&[_]u8{ 0x90, 36, 100 });
    test_support.render_bus(eng, &S.left, &S.right);
    try std.testing.expect(test_support.rms_of(&S.left) > 0.01);
    const layer = &eng.parts[0];
    const held = @reduce(.Max, @abs(layer.driven_offset.y_before));
    try std.testing.expect(layer.driven_offset.awake and held > 1e-3);
    eng.reset_processing();
    test_support.render_bus(eng, &S.left, &S.right);
    var loudest: f32 = 0.0;
    for (S.left, S.right) |l, r| loudest = @max(loudest, @max(@abs(l), @abs(r)));
    std.debug.print("\nreset on a value of {d:.6}: {d:.9} at most behind it\n", .{ held, loudest });
    try std.testing.expectEqual(@as(f32, 0.0), loudest);
}

test "reset: the first note after it starts on the values of the controls, not on the way from those of the last take" {
    const S = struct {
        var first: [2][BLOCK_SIZE * 80]f32 = undefined;
        var again: [2][BLOCK_SIZE * 80]f32 = undefined;
    };
    const ID = param.ParamID;
    const Value = struct { id: ID, start: f64, end: f64 };
    // Where the song starts, and where the host has automated it to by its end.
    const voices = [_]Value{
        .{ .id = .filter_cutoff, .start = 500.0, .end = 8300.0 }, .{ .id = .filter_resonance, .start = 0.1, .end = 0.8 },
        .{ .id = .filter_drive, .start = 0.0, .end = 0.6 },       .{ .id = .filter2_cutoff, .start = 900.0, .end = 12000.0 },
        .{ .id = .master_pan, .start = 0.0, .end = 0.7 },         .{ .id = .layer_level, .start = 0.8, .end = 0.2 },
        .{ .id = .master_volume, .start = 0.7, .end = 0.1 },
    };
    const effects = voices ++ [_]Value{
        .{ .id = .fx_delay_mix, .start = 0.5, .end = 0.9 },      .{ .id = .fx_delay_time_l, .start = 30.0, .end = 400.0 },
        .{ .id = .fx_delay_feedback, .start = 0.3, .end = 0.8 }, .{ .id = .fx_reverb_mix, .start = 0.3, .end = 0.8 },
        .{ .id = .fx_reverb_size, .start = 0.3, .end = 0.9 },    .{ .id = .fx_reverb_decay, .start = 0.3, .end = 0.9 },
        .{ .id = .eq_band_3_gain, .start = 6.0, .end = -12.0 },  .{ .id = .eq_band_3_freq, .start = 400.0, .end = 5000.0 },
        .{ .id = .eq_band_3_q, .start = 1.0, .end = 8.0 },       .{ .id = .fx_stereo_width, .start = 0.2, .end = -0.8 },
    };
    const Case = struct { what: []const u8, values: []const Value, layers: usize };
    for ([_]Case{
        .{ .what = "a note", .values = &voices, .layers = 1 },
        .{ .what = "two layers with delay, reverb and EQ", .values = &effects, .layers = 2 },
    }) |case| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        const Song = struct {
            fn at(e: *Engine, c: Case, end: bool) void {
                for (0..c.layers) |layer| {
                    for (c.values) |v| e.layer_state(layer).set_param(v.id, if (end) v.end else v.start);
                }
            }
        };
        for (0..case.layers) |layer| {
            eng.layer_state(layer).set_param(.layer_on, 1.0);
            eng.layer_state(layer).set_param(.osc1_engine, 1.0);
        }
        Song.at(eng, case, false);
        // Both takes from the same chance: a host's reset leaves that alone.
        eng.handle_midi_event(&[_]u8{0xFF});
        eng.handle_midi_event(&[_]u8{ 0x90, 48, 100 });
        render_bus(eng, &S.first[0], &S.first[1]);
        Song.at(eng, case, true);
        render_bus(eng, &S.again[0], &S.again[1]);
        // Back to the start: the reset, then the first block with its values.
        eng.reset_processing();
        eng.handle_midi_event(&[_]u8{0xFF});
        Song.at(eng, case, false);
        eng.handle_midi_event(&[_]u8{ 0x90, 48, 100 });
        render_bus(eng, &S.again[0], &S.again[1]);
        var apart: f32 = 0.0;
        var at: usize = 0;
        for (S.first, S.again) |one, two| for (one, two, 0..) |a, b, n| if (@abs(a - b) > apart) {
            apart = @abs(a - b);
            at = n;
        };
        const loud = rms_of(&S.first[0]);
        std.debug.print("\nafter a reset, {s}: the two takes {d:.6} apart at most (sample {d}), of {d:.4} rms\n", .{ case.what, apart, at, loud });
        try std.testing.expect(loud > 0.001);
        try std.testing.expectEqual(@as(f32, 0.0), apart);
    }
}

test "filter offset: once the drive has come and gone a note sounds as if it had never been there, bit for bit" {
    const S = struct {
        var notes: [2][BLOCK_SIZE * 100]f32 = undefined;
        var driven_note: [BLOCK_SIZE * 100]f32 = undefined;
        var plain_note: [BLOCK_SIZE * 100]f32 = undefined;
        var left: [BLOCK_SIZE * 400]f32 = undefined;
        var right: [BLOCK_SIZE * 400]f32 = undefined;
    };
    for (&S.notes, 0..) |*note, run| {
        const eng = try lopsided_engine();
        defer destroy_test_engine(eng);
        test_support.render_bus(eng, S.left[0 .. BLOCK_SIZE * 100], S.right[0 .. BLOCK_SIZE * 100]);
        if (run == 1) eng.param_state.set_param(.filter_drive, 0.5);
        eng.handle_midi_event(&[_]u8{ 0x90, 36, 100 });
        test_support.render_bus(eng, S.left[0 .. BLOCK_SIZE * 100], S.right[0 .. BLOCK_SIZE * 100]);
        @memcpy(if (run == 1) &S.driven_note else &S.plain_note, S.left[0 .. BLOCK_SIZE * 100]);
        eng.param_state.set_param(.filter_drive, 0.0);
        eng.handle_midi_event(&[_]u8{ 0x80, 36, 0 });
        test_support.render_bus(eng, &S.left, &S.right);
        eng.handle_midi_event(&[_]u8{ 0x90, 40, 100 });
        test_support.render_bus(eng, S.left[0 .. BLOCK_SIZE * 100], S.right[0 .. BLOCK_SIZE * 100]);
        @memcpy(note, S.left[0 .. BLOCK_SIZE * 100]);
    }
    try std.testing.expect(signal_diff_rms(&S.plain_note, &S.driven_note) > 1e-3);
    try std.testing.expect(test_support.rms_of(&S.notes[0]) > 0.01);
    try std.testing.expectEqualSlices(f32, &S.notes[0], &S.notes[1]);
}

/// A held A3 of `wave` through filter `ftype` at a cutoff of 4 kHz, the drive and resonance given (filter-core).
fn drive_render(ftype: f64, wave: f64, drive: f64, reso: f64, note: u8, out: []f32) !void {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, wave);
    eng.param_state.set_param(.filter_type, ftype);
    eng.param_state.set_param(.filter_cutoff, 4000.0);
    eng.param_state.set_param(.filter_resonance, reso);
    eng.param_state.set_param(.filter_drive, drive);
    eng.param_state.set_param(.env_sustain, 1.0);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (0..100) |_| eng.process(&l, &r, BLOCK_SIZE);
    eng.handle_midi_event(&[_]u8{ 0x90, note, 100 });
    var i: usize = 0;
    while (i < out.len) : (i += BLOCK_SIZE) {
        eng.process(&l, &r, BLOCK_SIZE);
        const m = @min(BLOCK_SIZE, out.len - i);
        @memcpy(out[i..][0..m], l[0..m]);
    }
}

/// The distortion of a tone at f0 in percent (partials 2 to 10).
fn drive_thd(x: []const f32, f0: f64) f64 {
    const fund = tone_power(x, f0, 44100.0);
    var h: f64 = 0;
    var k: f64 = 2;
    while (k <= 10) : (k += 1) h += tone_power(x, f0 * k, 44100.0);
    return 100.0 * @sqrt(h / fund);
}

fn drive_db(x: []const f32) f64 {
    var s: f64 = 0;
    for (x) |v| s += @as(f64, v) * v;
    return 10.0 * std.math.log10(s / @as(f64, @floatFromInt(x.len)));
}

test "filter drive: at rest the diode, K35 and Sallen-Key stay clean, at the top they are driven as before, and they sing as loud as before" {
    // A sine at full level, A3, cutoff 4 kHz, resonance 0.2 (filter-core).
    // Before: 5.8 %, 6.5 % and 3.0 % of distortion with the drive at rest.
    const types = [_]f64{ 5, 6, 7 };
    var buf: [44100]f32 = undefined;
    const f0 = 440.0 * std.math.pow(f64, 2.0, (57.0 - 69.0) / 12.0);
    for (types) |t| {
        try drive_render(t, 0, 0, 0.2, 57, &buf);
        const clean = drive_thd(buf[8820..], f0);
        const rest_db = drive_db(buf[8820..]);
        try drive_render(t, 0, 1, 0.2, 57, &buf);
        const driven = drive_thd(buf[8820..], f0);
        const top_db = drive_db(buf[8820..]);
        try drive_render(t, 1, 0, 0.2, 57, &buf);
        const saw_rest = drive_db(buf[8820..]);
        try drive_render(t, 1, 1, 0.2, 57, &buf);
        const saw_top = drive_db(buf[8820..]);
        try std.testing.expect(clean < 1.0);
        try std.testing.expect(driven > 30.0);
        // The drive changes the colour, not the level (within 1 dB for either).
        try std.testing.expect(@abs(top_db - rest_db) < 1.0);
        try std.testing.expect(@abs(saw_top - saw_rest) < 1.0);
    }
    // Self-oscillating, the core's curve sets the level: given no room there.
    try std.testing.expectEqual(@as(f32, 1.0), FilterDrive.headroom(.diode, 0.0, 1.0));
    try std.testing.expectEqual(@as(f32, 1.0), FilterDrive.headroom(.k35, 1.0, 0.2));
    try std.testing.expectEqual(@as(f32, 1.0), FilterDrive.headroom(.svf, 0.0, 0.0));
}

fn probe_gen(ftype: f64, wave: f64, cutoff: f64, drive: f64, reso: f64, note: u8, out: []f32) !void {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, wave);
    eng.param_state.set_param(.filter_type, ftype);
    eng.param_state.set_param(.filter_cutoff, cutoff);
    eng.param_state.set_param(.filter_resonance, reso);
    eng.param_state.set_param(.filter_drive, drive);
    eng.param_state.set_param(.env_sustain, 1.0);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (0..100) |_| eng.process(&l, &r, BLOCK_SIZE);
    eng.handle_midi_event(&[_]u8{ 0x90, note, 100 });
    var i: usize = 0;
    while (i < out.len) : (i += BLOCK_SIZE) {
        eng.process(&l, &r, BLOCK_SIZE);
        const m = @min(BLOCK_SIZE, out.len - i);
        @memcpy(out[i..][0..m], l[0..m]);
    }
}

test "filter drive: the types keep their order of warmth at half the drive, and one level at none" {
    // A sine at A4 through the cutoff of 2 kHz at a resonance of 0.7
    // (filters, 4-ResoChar), at a drive of 0.5: the SVF is the cleanest,
    // the ladder warmer, the diode warmest. At the drive's rest every type
    // is clean, the diode ladder by itself:
    // its input pair sees only x / (1 + k) of a tone below its peak.
    var buf: [44100]f32 = undefined;
    var thd: [3]f64 = undefined;
    for ([_]f64{ 0, 1, 5 }, 0..) |t, i| {
        try probe_gen(t, 0, 2000, 0.5, 0.7, 69, &buf);
        thd[i] = drive_thd(buf[8820..], 440.0);
    }
    try std.testing.expect(thd[0] < thd[1] and thd[1] < thd[2]);
    try probe_gen(5, 0, 2000, 0, 0.7, 69, &buf);
    try std.testing.expect(drive_thd(buf[8820..], 440.0) < 1.0);
    // A saw at A4, 2 kHz, no resonance (18-GainMatch): one level for all.
    var gain: [5]f64 = undefined;
    for ([_]f64{ 0, 7, 1, 5, 6 }, 0..) |t, i| {
        try probe_gen(t, 1, 2000, 0, 0.0, 69, &buf);
        gain[i] = drive_db(buf[8820..]);
    }
    try std.testing.expect(std.mem.max(f64, &gain) - std.mem.min(f64, &gain) < 1.0);
}

test "filter level: the five low-pass types sing at one level from no resonance to 0.7, at the drive's rest (filter_track.level_trim, 2026-11-26)" {
    // 18-GainMatch asks it at no resonance, P6-TopoMorph at 0.4. Before the
    // table: the diode 2.5 dB above the others at none and 2.8 dB below at
    // 0.7, the K35 1.8 dB above at 0.4.
    var buf: [44100]f32 = undefined;
    const ft = [_]f64{ 0, 1, 5, 6, 7 };
    // The settings of the two tests (A4 at 2 kHz, C4 at 1.5 kHz) and A4 at
    // 1.5 kHz up to 0.7. Not asked: the SVF and the ladder themselves part
    // by up to 1 dB at C4 through 2 kHz from 0.4 on, by 3 dB self-oscillating.
    // Without resonance the diode ladder is matched in the mean of six
    // settings only: its slope begins at a tenth of its cutoff, and what it
    // takes of a saw depends on the note against the cutoff (1.5 to 8.5 dB,
    // LEVEL_TRIM_DB). There it is held to 3 dB, the others to 1 dB.
    for ([_][3]f64{ .{ 69, 2000, 0.0 }, .{ 60, 1500, 0.4 }, .{ 69, 1500, 0.0 }, .{ 69, 1500, 0.4 }, .{ 69, 1500, 0.7 } }) |at| {
        const r = at[2];
        var lv: [5]f64 = undefined;
        for (ft, 0..) |t, i| {
            try probe_gen(t, 1, at[1], 0, r, @intFromFloat(at[0]), &buf);
            lv[i] = drive_db(buf[8820..]);
        }
        const others = [4]f64{ lv[0], lv[1], lv[3], lv[4] };
        try std.testing.expect(std.mem.max(f64, &others) - std.mem.min(f64, &others) < 1.0);
        const mean = 0.25 * (others[0] + others[1] + others[2] + others[3]);
        try std.testing.expect(@abs(lv[2] - mean) < (if (r == 0.0) @as(f64, 3.0) else 1.0));
    }
}

test "filter drive: at full drive the Sallen-Key is as loud as the other low-pass types, at any resonance" {
    // No louder than the loudest and no softer than the softest of the SVF,
    // the ladder and the K35, within the 1 dB the types are matched to at
    // the drive's rest. (Those three part by up to 5 dB among themselves.)
    var buf: [44100]f32 = undefined;
    for ([_]f64{ 0.0, 0.4, 0.7, 1.0 }) |r| for ([_][2]f64{ .{ 69, 2000 }, .{ 60, 1500 }, .{ 69, 1500 }, .{ 45, 1000 } }) |at| {
        var lv: [4]f64 = undefined;
        for ([_]f64{ 0, 1, 6, 7 }, &lv) |t, *v| {
            try probe_gen(t, 1, at[1], 1, r, @intFromFloat(at[0]), &buf);
            v.* = drive_db(buf[8820..]);
        }
        std.debug.print("\n  full drive, resonance {d:.1}, note {d:.0} at {d:.0} Hz: svf {d:.2}, ladder {d:.2}, k35 {d:.2}, sallen_key {d:.2} dB\n", .{ r, at[0], at[1], lv[0], lv[1], lv[2], lv[3] });
        try std.testing.expect(lv[3] > -40.0);
        try std.testing.expect(lv[3] < std.mem.max(f64, lv[0..3]) + 1.0);
        try std.testing.expect(lv[3] > std.mem.min(f64, lv[0..3]) - 1.0);
    };
}

test "filter drive: the same note twice through a driven, resonant filter is the same, sample for sample, for every type (#513)" {
    // Two takes of diode_acid_lead differed from the first sample at a drive
    // above 0 (-25 dB under the signal, 2026-11-26): a state the note
    // did not start from.
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    var first: [BLOCK_SIZE * 40]f32 = undefined;
    var second: [BLOCK_SIZE * 40]f32 = undefined;
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for ([_]f64{ 0, 1, 5, 6, 7 }) |t| {
        eng.param_state.set_param(.osc1_engine, 1.0);
        eng.param_state.set_param(.filter_type, t);
        eng.param_state.set_param(.filter_cutoff, 900.0);
        eng.param_state.set_param(.filter_resonance, 0.75);
        eng.param_state.set_param(.filter_drive, 0.35);
        eng.param_state.set_param(.env_release, 0.01);
        for (0..400) |_| eng.process(&l, &r, BLOCK_SIZE);
        for ([_]*[BLOCK_SIZE * 40]f32{ &first, &second }) |take| {
            eng.handle_midi_event(&[_]u8{ 0x90, 45, 110 });
            var i: usize = 0;
            while (i < take.len) : (i += BLOCK_SIZE) {
                eng.process(&l, &r, BLOCK_SIZE);
                @memcpy(take[i..][0..BLOCK_SIZE], l[0..]);
            }
            eng.handle_midi_event(&[_]u8{ 0x80, 45, 0 });
            for (0..400) |_| eng.process(&l, &r, BLOCK_SIZE);
        }
        var worst: f32 = 0.0;
        var top: f32 = 0.0;
        var top_second: f32 = 0.0;
        for (first, second) |a, b| {
            worst = @max(worst, @abs(a - b));
            top = @max(top, @abs(a));
            top_second = @max(top_second, @abs(b));
        }
        if (worst != 0.0) std.debug.print("\n[#513] type {d}: takes apart by {d:.1} dB under the signal\n", .{ t, 20.0 * @log10(worst / top) });
        // Both takes are heard (-40 dB at least): two silent ones are equal too.
        try std.testing.expect(top > 0.01 and top_second > 0.01);
        try std.testing.expectEqual(@as(f32, 0.0), worst);
    }
}

/// A minute of playing in small: `blocks` blocks of a part whose voices go
/// through the ladder, the sound into `out` (left and right after another).
const LadderScene = struct {
    name: []const u8,
    /// Oscillator 1's unison (a voice with a left and a right) and spread.
    unison: f64 = 1.0,
    oscillators: usize = 1,
    keytrack: f64 = 0.0,
    /// The cutoff moves under the notes.
    sweep: bool = false,
    /// A resonance above which the bass compensation bends.
    resonance: f64 = 0.6,
    /// Every key glides to its pitch, 2.8 blocks long: with key tracking its
    /// voice has a filter of its own that long, the others wait in the queue.
    glide: f64 = 0.0,
    /// Filter 2 comes under the notes in block 20 and goes in block 40, at
    /// this routing: the voices leave the queue and come back to it.
    second: ?f64 = null,
};

const LADDER_BLOCKS = 100;

/// Chains of each block: in lanes of four, and one or two at a time.
const LadderChains = [LADDER_BLOCKS][2]usize;

/// The keys down in block `b` of the scene below.
fn ladder_keys_down(b: usize) usize {
    if (b < 44) return b / 4 + 1;
    if (b < 60) return 11;
    return 11 -| ((b - 60) / 3 + 1);
}

/// Whether a key that is down glides in block `b` (LadderScene.glide).
fn ladder_key_glides(b: usize) bool {
    return (b < 44 and b % 4 < 3) or (b >= 50 and b < 53);
}

fn render_ladder_scene(scene: LadderScene, alone: bool, out: []f32, chains: *LadderChains) !void {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.test_ladders_alone = alone;
    eng.param_state.set_param(.filter_type, 1.0);
    eng.param_state.set_param(.filter_cutoff, 900.0);
    eng.param_state.set_param(.filter_resonance, scene.resonance);
    eng.param_state.set_param(.filter_keytrack, scene.keytrack);
    eng.param_state.set_param(.glide_time, scene.glide);
    eng.param_state.set_param(.osc1_engine, 1.0);
    eng.param_state.set_param(.osc1_uni_count, scene.unison);
    eng.param_state.set_param(.osc1_uni_detune, 0.2);
    eng.param_state.set_param(.osc1_uni_spread, 0.8);
    if (scene.oscillators > 1) {
        eng.param_state.set_param(.osc2_engine, 2.0);
        eng.param_state.set_param(.osc2_level, 0.5);
        eng.param_state.set_param(.osc2_pan, 0.5);
    }
    if (scene.second) |routing| {
        eng.param_state.set_param(.filter_routing, routing);
        eng.param_state.set_param(.filter2_cutoff, 700.0);
    }
    eng.param_state.set_param(.env_release, 0.03);
    const blocks = LADDER_BLOCKS;
    for (0..blocks) |b| {
        const before = [2]usize{ eng.ladders.ran_in_four, eng.ladders.ran_short };
        // One note more every four blocks up to eleven (groups of one to
        // four chains and what is left over), then one let go after another,
        // some in the block they came in, and one key struck again.
        if (b < 44 and b % 4 == 0) eng.handle_midi_event(&[_]u8{ 0x90, @intCast(36 + 3 * (b / 4)), 100 });
        if (b == 30) {
            eng.handle_midi_event(&[_]u8{ 0x90, 80, 90 });
            eng.handle_midi_event(&[_]u8{ 0x80, 80, 0 });
        }
        // The sixth key of the eleven: voices wait in the queue before it, and
        // it must not come onto the bus ahead of them.
        if (b == 50) eng.handle_midi_event(&[_]u8{ 0x90, 51, 70 });
        if (b >= 60 and b % 3 == 0) eng.handle_midi_event(&[_]u8{ 0x80, @intCast(36 + 3 * @as(usize, @min((b - 60) / 3, 10))), 0 });
        if (scene.sweep) eng.param_state.set_param(.filter_cutoff, 300.0 + 60.0 * @as(f64, @floatFromInt(b)));
        if (scene.second != null and (b == 20 or b == 40)) eng.param_state.set_param(.filter2_type, if (b == 20) 1.0 else 0.0);
        eng.process(out[b * BLOCK_SIZE ..][0..BLOCK_SIZE], out[(blocks + b) * BLOCK_SIZE ..][0..BLOCK_SIZE], BLOCK_SIZE);
        chains[b] = .{ eng.ladders.ran_in_four - before[0], eng.ladders.ran_short - before[1] };
    }
}

test "ladder: the voices' ladders run four at a time are bit for bit the voices one by one, mono and stereo, key tracked, under a sweep, coming and going" {
    const scenes = [_]LadderScene{
        .{ .name = "mono" },
        .{ .name = "mono, two oscillators at two places", .oscillators = 2 },
        .{ .name = "stereo unison", .unison = 4.0 },
        .{ .name = "mono, key tracked", .keytrack = 0.7 },
        .{ .name = "mono under a sweep", .sweep = true },
        .{ .name = "stereo, key tracked, under a sweep", .unison = 3.0, .keytrack = 0.5, .sweep = true },
        .{ .name = "mono, resonance 0.95", .resonance = 0.95 },
        .{ .name = "key tracked, the new key glides beside the others", .keytrack = 0.5, .glide = 0.008 },
        .{ .name = "mono, filter 2 on the right comes and goes", .second = 2.0 },
        .{ .name = "stereo, filter 2 behind it comes and goes", .unison = 3.0, .second = 0.0 },
    };
    const blocks = LADDER_BLOCKS;
    const a = std.testing.allocator;
    const one = try a.alloc(f32, 2 * blocks * BLOCK_SIZE);
    defer a.free(one);
    const four = try a.alloc(f32, 2 * blocks * BLOCK_SIZE);
    defer a.free(four);
    for (scenes) |scene| {
        var none: LadderChains = undefined;
        var chains: LadderChains = undefined;
        try render_ladder_scene(scene, true, one, &none);
        try render_ladder_scene(scene, false, four, &chains);
        var in_four: usize = 0;
        var short: usize = 0;
        for (chains) |c| {
            in_four += c[0];
            short += c[1];
        }
        var peak: f32 = 0.0;
        var apart: f32 = 0.0;
        for (one, four) |x, y| {
            peak = @max(peak, @abs(x));
            apart = @max(apart, @abs(x - y));
        }
        std.debug.print("\n  [ladder] {s}: {d} chains in lanes of four, {d} in one or two, largest difference {d:.9}, peak {d:.4}\n", .{ scene.name, in_four, short, apart, peak });
        for (none) |c| try std.testing.expectEqual([2]usize{ 0, 0 }, c);
        const sides: usize = if (scene.unison > 1.0) 2 else 1;
        for (chains, 0..) |c, b| {
            // A key tracked sweep works its coefficients out a voice and
            // sample: such voices go their own way. (In the first block the
            // cutoff stands at the sweep's start.)
            if (b > 0 and scene.sweep and scene.keytrack > 0.0) {
                try std.testing.expectEqual([2]usize{ 0, 0 }, c);
                continue;
            }
            // With filter 2 every voice goes its own way, until it has faded out.
            if (scene.second != null and b >= 20 and b < 50) {
                if (b < 40) try std.testing.expectEqual([2]usize{ 0, 0 }, c);
                continue;
            }
            // Every key that is down goes through the queue, and at most two
            // chains a block are left over from the fours; two more where
            // the voice of the key struck again (block 50) goes out its own
            // way and the queue is emptied before it.
            errdefer std.debug.print("\n  block {d}: {d} chains in four, {d} short, {d} keys\n", .{ b, c[0], c[1], ladder_keys_down(b) });
            if (scene.glide > 0.0) {
                // The voice that glides goes out its own way, and only that
                // one (up to block 30 no other voice sounds).
                const waiting = ladder_keys_down(b) - @intFromBool(ladder_key_glides(b));
                try std.testing.expect(c[0] + c[1] >= sides * waiting);
                if (b >= 4 and b < 30) try std.testing.expectEqual(sides * waiting, c[0] + c[1]);
                continue;
            }
            try std.testing.expect(c[0] + c[1] >= sides * ladder_keys_down(b));
            try std.testing.expect(c[1] <= @as(usize, if (b >= 50 and b < 54) 4 else 2));
        }
        try std.testing.expect(peak > 0.05);
        try std.testing.expectEqualSlices(u32, @ptrCast(one), @ptrCast(four));
    }
}

test "filter: the LFO without a slot in the matrix moves the cutoff of a filter, but not the formants' place (WP-513)" {
    // A state from before the formant filter's cutoff did something, with the
    // LFO's depth up and no slot (or one onto the cutoff, whose amount the
    // migration sets to 0), is to stand still as it did.
    const render = struct {
        fn run(filter_type: f64, depth: f64, out: *[48 * BLOCK_SIZE]f32) !void {
            const eng = try create_test_engine();
            defer destroy_test_engine(eng);
            eng.param_state.set_param(.osc1_engine, 1.0); // saw
            eng.param_state.set_param(.filter_type, filter_type);
            eng.param_state.set_param(.filter_cutoff, 1000.0);
            eng.param_state.set_param(.lfo_rate, 8.0);
            eng.param_state.set_param(.lfo_depth, depth);
            eng.handle_midi_event(&[_]u8{ 0x90, 48, 100 });
            var right: [BLOCK_SIZE]f32 = undefined;
            for (0..48) |b| eng.process(out[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &right, BLOCK_SIZE);
        }
    }.run;
    for ([_]f64{ 0.0, 3.0 }) |filter_type| {
        var still: [48 * BLOCK_SIZE]f32 = undefined;
        var moved: [48 * BLOCK_SIZE]f32 = undefined;
        try render(filter_type, 0.0, &still);
        try render(filter_type, 1.0, &moved);
        var diff: f32 = 0.0;
        var peak: [2]f32 = .{ 0.0, 0.0 };
        for (still, moved) |x, y| {
            diff = @max(diff, @abs(x - y));
            peak = .{ @max(peak[0], @abs(x)), @max(peak[1], @abs(y)) };
        }
        std.debug.print("\n[WP-513] filter type {d}: the LFO without a slot changes the sound by {d:.6} (peaks {d:.3}, {d:.3})\n", .{ filter_type, diff, peak[0], peak[1] });
        try std.testing.expect(peak[0] > 0.01 and peak[1] > 0.01);
        if (filter_type == 3.0) try std.testing.expectEqual(@as(f32, 0.0), diff) else try std.testing.expect(diff > 0.01 * peak[0]);
    }
}

test "filter: the formants moved by an LFO leave no sidebands at the block rate (WP-513)" {
    // A sine near the place of A's formants through the formant filter, the
    // LFO through the matrix onto the cutoff (the place) by an octave. What
    // is set once a block and steps stands 39.5 dB under the sine, one block
    // beside it.
    var off: [2]f64 = undefined;
    for (&off, [_]f64{ 0.0, 1.0 }) |*db, amount| {
        const eng = try test_support.sine_test_engine(0);
        defer destroy_test_engine(eng);
        const ps = &eng.param_state;
        ps.set_param(.filter_bypass, 0.0);
        ps.set_param(.filter_type, 3.0);
        ps.set_param(.filter_cutoff, 1000.0);
        ps.set_param(.lfo_rate, 4.0);
        ps.set_param(.lfo_depth, 1.0);
        ps.set_param(@enumFromInt(param.MOD_MATRIX_BASE), 0.0);
        ps.set_param(@enumFromInt(param.MOD_MATRIX_BASE + 1), 0.0);
        ps.set_param(@enumFromInt(param.MOD_MATRIX_BASE + 2), amount);
        eng.handle_midi_event(&[_]u8{ 0x90, 84, 100 }); // 1046.5 Hz
        var rec: [344 * BLOCK_SIZE]f32 = undefined;
        var right: [BLOCK_SIZE]f32 = undefined;
        for (0..40) |_| eng.process(rec[0..BLOCK_SIZE], &right, BLOCK_SIZE);
        for (0..344) |b| eng.process(rec[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &right, BLOCK_SIZE);
        var power: f64 = 0.0;
        for (rec) |x| power += @as(f64, x) * x;
        try std.testing.expect(@sqrt(power / @as(f64, rec.len)) > 0.01);
        db.* = try test_support.block_rate_sidebands_db(&rec, 44100.0, 1046.5, 44100.0 / 128.0);
    }
    std.debug.print("[WP-513] the formants' place moved by an LFO of 4 Hz: {d:.1} dB at the block rate, {d:.1} at rest\n", .{ off[1], off[0] });
    try std.testing.expect(off[1] < -70.0);
}

/// The formant filter written out on its own, in double precision and from
/// the tables alone, every band solved anew for every sample: what the
/// engine's is held to while its controls move.
const FormantTruth = struct {
    z1: [5]f64 = .{0.0} ** 5,
    z2: [5]f64 = .{0.0} ** 5,

    fn next(self: *FormantTruth, x: f64, morph: f64, cutoff: f64, reso: f64, rate: f64) f64 {
        const old_k = [5]f64{ 0.03, 0.04, 0.06, 0.14, 0.2 };
        const lo: usize = @min(3, @as(usize, @intFromFloat(morph * 4.0)));
        const t = morph * 4.0 - @as(f64, @floatFromInt(lo));
        const place = std.math.pow(f64, cutoff / 1000.0, 1.0 / 3.0);
        var sum: f64 = 0.0;
        var loudest: f64 = 1.0;
        for (0..5) |b| {
            const from: f64 = formant_mod.VOWEL_FORMANTS[lo][b];
            const to: f64 = formant_mod.VOWEL_FORMANTS[lo + 1][b];
            const sung = from * std.math.pow(f64, to / from, t);
            const hz = @min(0.45 * rate, sung * place);
            const wide = std.math.clamp(50.0 + 0.05 * sung, 50.0, 300.0) * place * std.math.pow(f64, 0.25, reso);
            const k = std.math.clamp(wide / hz, 0.01, 2.0);
            const g = @tan(std.math.pi * hz / rate);
            // The integrators' trapezoid: v1 the band-pass, v2 the low-pass.
            const v1 = (self.z1[b] + g * (x - self.z2[b])) / (1.0 + g * (g + k));
            const v2 = self.z2[b] + g * v1;
            self.z1[b] = 2.0 * v1 - self.z1[b];
            self.z2[b] = 2.0 * v2 - self.z2[b];
            const gain = @as(f64, formant_mod.VOWEL_GAINS[lo][b]) * (1.0 - t) + @as(f64, formant_mod.VOWEL_GAINS[lo + 1][b]) * t;
            loudest = @max(loudest, gain);
            sum += v1 * gain * @sqrt(k / old_k[b]) * (1.0 + (2.0 - k) * 0.15);
        }
        return sum * 0.7 / @sqrt(loudest);
    }
};

test "filter: the formant filter with its vowel, place or width swept 20 times a second is the one worked out for every sample (WP-513)" {
    const formant = formant_mod;
    const blocks = 344;
    const rate = 44100.0;
    const alloc = std.testing.allocator;
    const track = try alloc.create(formant.Track);
    defer alloc.destroy(track);
    const buf = try alloc.alloc([4][blocks * BLOCK_SIZE]f64, 1);
    defer alloc.free(buf);
    const tone = &buf[0][0];
    const truth = &buf[0][1];
    const beside = &buf[0][2];
    const stepped = &buf[0][3];
    for ([_][]const u8{ "vowel", "place", "width" }, 0..) |name, which| {
        var exact: FormantTruth = .{};
        var ours = formant.FormantFilter.init(rate);
        var old = formant.FormantFilter.init(rate);
        var power = [_]f64{0.0} ** 2;
        for (0..blocks) |b| {
            var in: [BLOCK_SIZE]f32 = undefined;
            var out: [BLOCK_SIZE]f32 = undefined;
            // All the way from end to end, as fast as the LFO goes.
            var path: [3][BLOCK_SIZE]f32 = .{ [_]f32{0.12} ** BLOCK_SIZE, [_]f32{1000.0} ** BLOCK_SIZE, [_]f32{0.0} ** BLOCK_SIZE };
            for (&in, 0..) |*x, i| {
                const at = @as(f64, @floatFromInt(b * BLOCK_SIZE + i)) / rate;
                x.* = @floatCast(0.3 * @sin(2.0 * std.math.pi * 1046.5 * at));
                const lfo = @sin(2.0 * std.math.pi * 20.0 * at);
                path[which][i] = @floatCast(if (which == 1) 1000.0 * std.math.exp2(2.0 * lfo) else 0.5 + 0.5 * lfo);
            }
            track.set(.{ .morph = &path[0], .cutoff = &path[1], .ratio = 1.0, .reso = &path[2] }, rate);
            ours.run(&in, &out, 1.0, track);
            // As it was: the controls at the block's end, for all of it.
            old.set_shape(path[0][BLOCK_SIZE - 1], formant.place_ratio(path[1][BLOCK_SIZE - 1]), formant.width_ratio(path[2][BLOCK_SIZE - 1]));
            for (in, out, 0..) |x, y, i| {
                const n = b * BLOCK_SIZE + i;
                const want = exact.next(x, path[0][i], path[1][i], path[2][i], rate);
                const window = 0.5 - 0.5 * @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(n)) / @as(f64, blocks * BLOCK_SIZE));
                tone[n] = @as(f64, y) * window;
                truth[n] = want * window;
                beside[n] = (@as(f64, y) - want) * window;
                stepped[n] = (@as(f64, old.process_sample(x)) - want) * window;
                power[0] += @as(f64, y) * y;
                power[1] += want * want;
            }
        }
        const energy = struct {
            fn all(x: []const f64) f64 {
                var e: f64 = 0.0;
                for (x) |v| e += v * v;
                return e;
            }
            /// At the block rate and its multiples beside the sine.
            fn grid(x: []const f64) f64 {
                var e: f64 = 0.0;
                for ([_]f64{ -2.0, -1.0, 1.0, 2.0, 3.0, 4.0, 6.0, 8.0 }) |k| {
                    const hz = 1046.5 + k * rate / 128.0;
                    e += test_support.band_energy(x, rate, hz - 100.0, hz + 100.0);
                }
                return e;
            }
        };
        const sounding = test_support.band_energy(truth, rate, 896.5, 1196.5);
        const at_rate = 10.0 * @log10(energy.grid(beside) / sounding);
        const was = 10.0 * @log10(energy.grid(stepped) / sounding);
        const broad = 10.0 * @log10(energy.all(beside) / energy.all(truth));
        std.debug.print("[WP-513] the {s} swept 20 times a second, off the filter worked out for every sample: {d:.1} dB at the block rate and its multiples, {d:.1} dB over all; set once a block {d:.1} dB\n", .{ name, at_rate, broad, was });
        for (power) |p| try std.testing.expect(@sqrt(p / @as(f64, blocks * BLOCK_SIZE)) > 0.01);
        try std.testing.expect(at_rate < -70.0);
        try std.testing.expect(was > -70.0);
    }
}

test "filter: each note of a chord has the vowel its own velocity sets, as it had in a state from before (WP-513)" {
    // Velocity (source 4) onto the morph (target 6), where a state's slot
    // onto the resonance goes. The vowel of a soft note is its own: with a
    // loud one struck after it the two sound as the sum of each alone.
    const render = struct {
        fn run(notes: []const [2]u8, out: *[60 * BLOCK_SIZE]f32) !void {
            const eng = try test_support.sine_test_engine(0);
            defer destroy_test_engine(eng);
            const ps = &eng.param_state;
            ps.set_param(.osc1_engine, 1.0); // saw
            ps.set_param(.filter_bypass, 0.0);
            ps.set_param(.filter_type, 3.0);
            ps.set_param(.filter_cutoff, 1000.0);
            ps.set_param(.filter_morph, 0.5);
            ps.set_param(@enumFromInt(param.MOD_MATRIX_BASE), 4.0);
            ps.set_param(@enumFromInt(param.MOD_MATRIX_BASE + 1), 6.0);
            ps.set_param(@enumFromInt(param.MOD_MATRIX_BASE + 2), 0.5);
            for (notes) |n| eng.handle_midi_event(&[_]u8{ 0x90, n[0], n[1] });
            var right: [60 * BLOCK_SIZE]f32 = undefined;
            test_support.render_bus(eng, out, &right);
        }
    }.run;
    var soft: [60 * BLOCK_SIZE]f32 = undefined;
    var loud: [60 * BLOCK_SIZE]f32 = undefined;
    var both: [60 * BLOCK_SIZE]f32 = undefined;
    try render(&.{.{ 48, 20 }}, &soft);
    try render(&.{.{ 55, 120 }}, &loud);
    try render(&.{ .{ 48, 20 }, .{ 55, 120 } }, &both);
    var sum: f64 = 0.0;
    var quietest: f64 = 0.0;
    var diff: f64 = 0.0;
    for (soft, loud, both) |a, b, c| {
        sum += @as(f64, a + b) * (a + b);
        quietest += @as(f64, a) * a;
        diff += @as(f64, c - a - b) * (c - a - b);
    }
    const off = 10.0 * @log10(diff / sum);
    std.debug.print("[WP-513] a soft and a loud note together against the sum of each alone: {d:.1} dB; the soft one alone {d:.1} dBFS\n", .{ off, 10.0 * @log10(quietest / @as(f64, soft.len)) });
    try std.testing.expect(@sqrt(quietest / @as(f64, soft.len)) > 0.001);
    try std.testing.expect(off < -70.0);
}

test "filter: the formant filter's vowel follows the morph and the matrix's morph target alike; the cutoff moves its formants, the resonance does not change its vowel (WP-513)" {
    // A saw at C3 under the formant filter, 24 blocks from the note.
    const Case = struct { morph: f64, macro_to_morph: f64 = 0.0, cutoff: f64 = 1000.0, reso: f64 = 0.0 };
    const render = struct {
        fn run(c: Case, out: *[24 * BLOCK_SIZE]f32) !void {
            const eng = try create_test_engine();
            defer destroy_test_engine(eng);
            eng.param_state.set_param(.osc1_engine, 1.0); // saw
            eng.param_state.set_param(.filter_type, 3.0);
            eng.param_state.set_param(.filter_morph, c.morph);
            eng.param_state.set_param(.filter_cutoff, c.cutoff);
            eng.param_state.set_param(.filter_resonance, c.reso);
            if (c.macro_to_morph != 0.0) {
                // Macro 1 (source 6) at 1 onto the morph (target 6).
                eng.param_state.set_param(.macro_1, 1.0);
                eng.param_state.set_param(@enumFromInt(param.MOD_MATRIX_BASE), 6.0);
                eng.param_state.set_param(@enumFromInt(param.MOD_MATRIX_BASE + 1), 6.0);
                eng.param_state.set_param(@enumFromInt(param.MOD_MATRIX_BASE + 2), c.macro_to_morph);
            }
            eng.handle_midi_event(&[_]u8{ 0x90, 48, 100 });
            var right: [BLOCK_SIZE]f32 = undefined;
            for (0..24) |b| eng.process(out[b * BLOCK_SIZE ..][0..BLOCK_SIZE], &right, BLOCK_SIZE);
        }
    }.run;
    var a: [24 * BLOCK_SIZE]f32 = undefined;
    var b: [24 * BLOCK_SIZE]f32 = undefined;
    // Morph 0.56 against morph 0.06 and the macro adding 0.5 through the
    // matrix: the same vowel (a migrated state's resonance slots go there).
    try render(.{ .morph = 0.56 }, &a);
    try render(.{ .morph = 0.06, .macro_to_morph = 0.5 }, &b);
    var diff: f32 = 0.0;
    var peak: f32 = 0.0;
    for (a[8 * BLOCK_SIZE ..], b[8 * BLOCK_SIZE ..]) |x, y| {
        diff = @max(diff, @abs(x - y));
        peak = @max(peak, @abs(x));
    }
    // The vowel A (F1 730 Hz) and I (F1 270, F2 2290): the morph changes the
    // sound; the cutoff at 2 kHz moves A's F1 up by a third of an octave.
    var vowel_a: [24 * BLOCK_SIZE]f32 = undefined;
    var vowel_i: [24 * BLOCK_SIZE]f32 = undefined;
    var a_high: [24 * BLOCK_SIZE]f32 = undefined;
    var a_sharp: [24 * BLOCK_SIZE]f32 = undefined;
    try render(.{ .morph = 0.0 }, &vowel_a);
    try render(.{ .morph = 0.5 }, &vowel_i);
    try render(.{ .morph = 0.0, .cutoff = 2000.0 }, &a_high);
    try render(.{ .morph = 0.0, .reso = 1.0 }, &a_sharp);
    const sr: f64 = 44100.0; // create_test_engine
    const tail = 8 * BLOCK_SIZE;
    // C3's partials near F1: 130.8 Hz apart; 785 (6th) near 730, 262 (2nd)
    // near 270; with the cutoff at 2 kHz F1 sits at 730 * 1.26 = 920 (the
    // 7th, 916 Hz).
    const a6 = tone_power(vowel_a[tail..], 784.9, sr);
    const a2 = tone_power(vowel_a[tail..], 261.6, sr);
    const vi6 = tone_power(vowel_i[tail..], 784.9, sr);
    const vi2 = tone_power(vowel_i[tail..], 261.6, sr);
    const h7 = tone_power(a_high[tail..], 915.7, sr);
    const h4 = tone_power(a_high[tail..], 523.3, sr);
    const a7 = tone_power(vowel_a[tail..], 915.7, sr);
    const a4 = tone_power(vowel_a[tail..], 523.3, sr);
    const s6 = tone_power(a_sharp[tail..], 784.9, sr);
    const s2 = tone_power(a_sharp[tail..], 261.6, sr);
    std.debug.print("\n[WP-513] formant in the engine: morph 0.56 against 0.06 + matrix 0.5 differ by {e:.2} (peak {d:.3}); A 6th/2nd {d:.1} dB, I {d:.1} dB; 7th/4th A {d:.1} dB, cutoff 2 kHz {d:.1} dB; A sharp 6th/2nd {d:.1} dB\n", .{ diff, peak, 10.0 * std.math.log10(a6 / a2), 10.0 * std.math.log10(vi6 / vi2), 10.0 * std.math.log10(a7 / a4), 10.0 * std.math.log10(h7 / h4), 10.0 * std.math.log10(s6 / s2) });
    try std.testing.expect(peak > 0.01);
    try std.testing.expect(diff < 1e-4 * peak);
    // A brings the 6th over the 2nd, I the 2nd over the 6th.
    try std.testing.expect(a6 > 4.0 * a2 and vi2 > 4.0 * vi6);
    // The cutoff moves F1 from the 6th to the 7th: the 7th gains on the 4th.
    try std.testing.expect(h7 / h4 > 2.0 * (a7 / a4));
    // Sharper, A stays A.
    try std.testing.expect(s6 > 4.0 * s2);
}

const Tracked = struct { kind: usize, cutoff: f64, keytrack: f64, note: u8, envelope: bool };

/// The first blocks of a saw through a filter, its controls at rest before.
fn tracked_take(how: Tracked, out: []f32) !void {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.filter_type, @floatFromInt(how.kind));
    eng.param_state.set_param(.filter_cutoff, how.cutoff);
    eng.param_state.set_param(.filter_resonance, 0.3);
    eng.param_state.set_param(.filter_keytrack, how.keytrack);
    // With its envelope the voice has a filter of its own (voice_mod.zig).
    if (how.envelope) eng.param_state.set_param(.fenv_amount, 0.1);
    var silence: [2][BLOCK_SIZE]f32 = undefined;
    for (0..200) |_| eng.process(&silence[0], &silence[1], BLOCK_SIZE);
    eng.handle_midi_event(&[_]u8{ 0x90, how.note, 100 });
    for (0..out.len / BLOCK_SIZE) |block| render_bus(eng, out[block * BLOCK_SIZE ..][0..BLOCK_SIZE], &silence[1]);
}

/// How far `b` is from `a`, of `a`.
fn off_by(a: []const f32, b: []const f32) f64 {
    var sound: f64 = 0.0;
    var apart: f64 = 0.0;
    for (a, b) |x, y| {
        sound += @as(f64, x) * x;
        apart += (@as(f64, x) - y) * (@as(f64, x) - y);
    }
    return @sqrt(apart / sound);
}

test "filter: the key tracking moves the cutoff k octaves an octave of the keys, in every filter" {
    // A key with tracking sounds as the same key without, the cutoff set so
    // many octaves away: nearer to it than that cutoff 3 cents off does.
    // From 700 Hz the cutoffs are 87 Hz to 11.2 kHz: none is held at an end,
    // not the comb's either, whose loop is 3 samples at least (14.7 kHz),
    // and C8 is heard through the steepest of them.
    var largest: f64 = 0.0;
    var least: f64 = 1.0;
    var held = true;
    for (0..8) |kind| for ([_]bool{ false, true }) |envelope| for ([_]f64{ 0.25, 0.5, 0.75, 1.0 }) |k| {
        // C1 to C8; the voice's own filter at two of them.
        const notes: []const u8 = if (envelope) &.{ 36, 96 } else &.{ 24, 36, 48, 60, 72, 84, 96, 108 };
        for (notes) |note| {
            const octaves = k * (@as(f64, @floatFromInt(note)) - 60.0) / 12.0;
            const want = 700.0 * std.math.exp2(octaves);
            var tracked: [10 * BLOCK_SIZE]f32 = undefined;
            var set: [10 * BLOCK_SIZE]f32 = undefined;
            var beside: [10 * BLOCK_SIZE]f32 = undefined;
            try tracked_take(.{ .kind = kind, .cutoff = 700.0, .keytrack = k, .note = note, .envelope = envelope }, &tracked);
            try tracked_take(.{ .kind = kind, .cutoff = want, .keytrack = 0.0, .note = note, .envelope = envelope }, &set);
            try tracked_take(.{ .kind = kind, .cutoff = want * std.math.exp2(3.0 / 1200.0), .keytrack = 0.0, .note = note, .envelope = envelope }, &beside);
            const off = off_by(&set, &tracked);
            const three_cents = off_by(&set, &beside);
            largest = @max(largest, off / three_cents);
            least = @min(least, three_cents);
            // 3 cents are heard by the measure: over what single precision
            // leaves of a sound (1e-5, 100 dB down), which is there itself.
            const sounds = rms_of(&tracked) > 0.001 and rms_of(&set) > 0.001;
            if (!(sounds and three_cents > 1e-5 and off < three_cents)) {
                held = false;
                std.debug.print("\n  filter {d}, envelope {}, tracking {d}, key {d}: {d:.6} off, 3 cents are {d:.6}\n", .{ kind, envelope, k, note, off, three_cents });
            }
        }
    };
    std.debug.print("\n  key tracking: at most {d:.3} of what 3 cents make, and those at least {d:.6} of the sound\n", .{ largest, least });
    try std.testing.expect(held);
}

test "filter: the key tracking starts without a step, in every filter" {
    // Below 0.01 it counted as none, and started there at once. The knob a hair to either side of that place and of its rest
    // gives the same sound; 90 dB is what two ways of one calculation are
    // held to. Four octaves of C8 times the knob's hair of 1e-7 are 3e-7 of
    // the cutoff, 130 dB down.
    const hair = 1e-7;
    var last: f64 = 0.0;
    for (0..8) |kind| {
        for ([_][2]f64{ .{ 0.0, hair }, .{ 0.01, 0.01 + hair } }) |pair| {
            var out: [2][40 * BLOCK_SIZE]f32 = undefined;
            for (&out, pair) |*take, amount| {
                const eng = try create_test_engine();
                defer destroy_test_engine(eng);
                eng.param_state.set_param(.filter_type, @floatFromInt(kind));
                eng.param_state.set_param(.filter_cutoff, 3000.0);
                eng.param_state.set_param(.filter_resonance, 0.3);
                eng.param_state.set_param(.filter_keytrack, amount);
                var r: [BLOCK_SIZE]f32 = undefined;
                eng.handle_midi_event(&[_]u8{ 0x90, 108, 100 });
                for (0..40) |block| render_bus(eng, take[block * BLOCK_SIZE ..][0..BLOCK_SIZE], &r);
            }
            var apart: f64 = 0.0;
            var loudest: f64 = 0.0;
            for (out[0], out[1]) |a, b| {
                apart = @max(apart, @abs(@as(f64, a) - b));
                loudest = @max(loudest, @abs(@as(f64, a)));
            }
            const db = 20.0 * std.math.log10(apart / loudest + 1e-20);
            std.debug.print("\n  filter {d}, key tracking {d} and a hair: {d:.1} dB apart, peak {d:.4}\n", .{ kind, pair[0], db, loudest });
            try std.testing.expect(loudest > 0.001);
            last = @max(last, db + 200.0);
        }
    }
    try std.testing.expect(last - 200.0 < -90.0);
}

/// A held saw through a filter, the drift of every voice standing at half its
/// way: the first blocks of it, with an envelope of `envelope` octaves on the
/// cutoff. At `drift` 0 its pitch stands where the drift of 1 has it.
fn drifted_take(kind: usize, drift: f64, envelope: f64, cutoff: f64, out: []f32) !void {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.filter_type, @floatFromInt(kind));
    eng.param_state.set_param(.filter_cutoff, cutoff);
    eng.param_state.set_param(.filter_resonance, 0.3);
    eng.param_state.set_param(.drift_amount, drift);
    if (drift == 0.0) eng.param_state.set_param(.osc1_detune, 0.5 * drift_mod.max_pitch_drift);
    eng.param_state.set_param(.fenv_amount, envelope);
    var silence: [2][BLOCK_SIZE]f32 = undefined;
    for (0..200) |_| eng.process(&silence[0], &silence[1], BLOCK_SIZE);
    for (&eng.drift.states) |*st| st.value = 0.5;
    eng.handle_midi_event(&[_]u8{ 0x90, 48, 100 });
    for (0..out.len / BLOCK_SIZE) |block| render_bus(eng, out[block * BLOCK_SIZE ..][0..BLOCK_SIZE], &silence[1]);
}

test "filter: the drift moves the cutoff of a voice with a filter envelope as that of one without, in every filter" {
    // An envelope of a millionth of an octave gives the voice a filter of
    // its own and moves nothing: the two are the same sound, nearer to each
    // other than a cutoff 3 cents off. The drift is at 100 cents here, and it
    // does reach the cutoff: without it, the pitch set to the same, the sound
    // is further away than 3 cents, and near again with the cutoff set up by
    // those 100.
    var held = true;
    for (0..8) |kind| {
        var shared: [10 * BLOCK_SIZE]f32 = undefined;
        var own: [10 * BLOCK_SIZE]f32 = undefined;
        var beside: [10 * BLOCK_SIZE]f32 = undefined;
        var still: [10 * BLOCK_SIZE]f32 = undefined;
        var still_up: [10 * BLOCK_SIZE]f32 = undefined;
        try drifted_take(kind, 0.0, 0.0, 1000.0, &still);
        try drifted_take(kind, 0.0, 0.0, 1000.0 * std.math.exp2(1.0 / 12.0), &still_up);
        try drifted_take(kind, 1.0, 0.0, 1000.0, &shared);
        try drifted_take(kind, 1.0, 1e-6, 1000.0, &own);
        try drifted_take(kind, 1.0, 0.0, 1000.0 * std.math.exp2(3.0 / 1200.0), &beside);
        const off = off_by(&shared, &own);
        const moved = off_by(&shared, &still);
        const moved_up = off_by(&shared, &still_up);
        const three_cents = off_by(&shared, &beside);
        const good = rms_of(&shared) > 0.001 and rms_of(&own) > 0.001 and three_cents > 1e-5 and off < three_cents and
            moved > three_cents and moved_up < 0.5 * moved;
        std.debug.print("\n  filter {d}: {d:.6} apart with an envelope, 3 cents are {d:.6}; without drift {d:.6}, the cutoff set up {d:.6}: {s}\n", .{ kind, off, three_cents, moved, moved_up, if (good) "held" else "FAILED" });
        held = held and good;
    }
    try std.testing.expect(held);
}

/// How far the level of a held sine of 523 Hz steps where a block begins,
/// while `moved` is thrown from one value to another: the largest share of
/// the level by which the samples there leave the sine (which goes on as
/// x[i+1] = 2 cos(w) x[i] - x[i-1]), the same inside the blocks, and the
/// level's way in dB.
fn level_steps(kind: u8, moved: param.ParamID, from: f64, to: f64) ![3]f64 {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 0.0);
    eng.param_state.set_param(.filter_type, @floatFromInt(kind));
    eng.param_state.set_param(.filter_cutoff, 1000.0);
    eng.param_state.set_param(.filter_resonance, 0.3);
    eng.param_state.set_param(.env_sustain, 1.0);
    eng.param_state.set_param(moved, from);
    const n = 200 * BLOCK_SIZE;
    var out: [n]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (0..40) |_| render_bus(eng, out[0..BLOCK_SIZE], &r);
    eng.handle_midi_event(&[_]u8{ 0x90, 72, 100 });
    for (0..200) |block| {
        if (block == 100) eng.param_state.set_param(moved, to);
        render_bus(eng, out[block * BLOCK_SIZE ..][0..BLOCK_SIZE], &r);
    }
    const turn = 2.0 * @cos(std.math.tau * 440.0 * std.math.exp2(3.0 / 12.0) / 44100.0);
    var at_edges: f64 = 0.0;
    var inside: f64 = 0.0;
    var quietest: f64 = std.math.inf(f64);
    var loudest: f64 = 0.0;
    for (99..199) |block| {
        const level = @sqrt(2.0) * rms_of(out[block * BLOCK_SIZE ..][0..BLOCK_SIZE]);
        quietest = @min(quietest, level);
        loudest = @max(loudest, level);
        for (0..BLOCK_SIZE) |i| {
            const at = block * BLOCK_SIZE + i;
            const off = @abs(@as(f64, out[at + 1]) - turn * out[at] + out[at - 1]) / level;
            // A step between two blocks is in the two that reach over it.
            if (i == 0 or i == BLOCK_SIZE - 1) at_edges = @max(at_edges, off) else inside = @max(inside, off);
        }
    }
    try std.testing.expect(quietest > 0.001);
    return .{ at_edges, inside, 20.0 * std.math.log10(loudest / quietest) };
}

test "filter level: a thrown resonance or cutoff moves the level without a step from block to block, in every filter with a gain of its own" {
    // A step of 0.02 dB (0.0023 of the level) is what the measurement of a
    // swept control allows a held sine of this pitch.
    var held = true;
    // SVF, ladder, diode, K35, Sallen-Key: their gain hangs on both.
    for ([_]voice.FilterAlgorithm{ .svf, .ladder, .diode, .k35, .sallen_key }) |algo| {
        const kind: u8 = @intFromEnum(algo);
        for ([_]struct { param.ParamID, f64, f64 }{
            .{ .filter_resonance, 0.3, 0.0 },
            .{ .filter_resonance, 0.0, 0.6 },
            .{ .filter_cutoff, 1000.0, 4000.0 },
            .{ .filter_cutoff, 4000.0, 1000.0 },
        }) |throw| {
            const edges, const inside, const way = try level_steps(kind, throw[0], throw[1], throw[2]);
            std.debug.print("\n  {s}, {s} from {d} to {d}: at the blocks' edges {d:.5} of the level, inside {d:.5}; the level moves by {d:.1} dB\n", .{ @tagName(algo), @tagName(throw[0]), throw[1], throw[2], edges, inside, way });
            if (edges > inside + 0.0023) held = false;
        }
    }
    try std.testing.expect(held);
}

test "a voice that gets two sides while it sounds goes on as it was, through every filter and way" {
    // A unison of oscillator 3 at no level: nothing of it is heard, and it
    // takes every voice from the middle to two sides and back. The one beside
    // it plays the same without.
    const ID = param.ParamID;
    // Both turn a control before block `at`: two filters run while the one
    // fades. The voice gets its sides at blocks 0 and 16.
    const Turn = struct { at: usize, id: ID, to: f64 };
    const Case = struct { name: []const u8, set: []const struct { ID, f64 }, turn: ?Turn = null };
    const cases = [_]Case{
        .{ .name = "svf", .set = &.{.{ .filter_type, 0 }} },
        .{ .name = "ladder", .set = &.{.{ .filter_type, 1 }} },
        .{ .name = "comb", .set = &.{.{ .filter_type, 2 }} },
        .{ .name = "formant", .set = &.{.{ .filter_type, 3 }} },
        .{ .name = "phaser", .set = &.{.{ .filter_type, 4 }} },
        .{ .name = "diode", .set = &.{.{ .filter_type, 5 }} },
        .{ .name = "k35", .set = &.{.{ .filter_type, 6 }} },
        .{ .name = "sallen-key", .set = &.{.{ .filter_type, 7 }} },
        .{ .name = "filter 2 behind it", .set = &.{ .{ .filter2_type, 1 }, .{ .filter2_cutoff, 900 }, .{ .filter2_resonance, 0.6 }, .{ .filter_routing, 0 } } },
        .{ .name = "filter 2 beside it", .set = &.{ .{ .filter2_type, 1 }, .{ .filter2_cutoff, 900 }, .{ .filter2_resonance, 0.6 }, .{ .filter_routing, 1 } } },
        .{ .name = "filter 2 on the right", .set = &.{ .{ .filter2_type, 1 }, .{ .filter2_cutoff, 900 }, .{ .filter2_resonance, 0.6 }, .{ .filter_routing, 2 } } },
        .{ .name = "with a sub", .set = &.{.{ .sub_level, 0.5 }} },
        .{ .name = "High", .set = &.{.{ .quality_tier, 1 }} },
        .{ .name = "High, bent", .set = &.{ .{ .quality_tier, 1 }, .{ .osc1_warp1_mode, 1 }, .{ .osc1_warp1_amount, 0.4 } } },
        .{ .name = "Ultra, bent", .set = &.{ .{ .quality_tier, 2 }, .{ .osc1_warp1_mode, 1 }, .{ .osc1_warp1_amount, 0.4 } } },
        .{ .name = "from one filter to the next", .set = &.{.{ .filter_type, 0 }}, .turn = .{ .at = 0, .id = .filter_type, .to = 1 } },
        .{ .name = "filter 2 from behind to the right in this block", .set = &.{ .{ .filter2_type, 1 }, .{ .filter2_cutoff, 900 }, .{ .filter2_resonance, 0.6 }, .{ .filter_routing, 0 } }, .turn = .{ .at = 0, .id = .filter_routing, .to = 2 } },
        .{ .name = "the same, a block before", .set = &.{ .{ .filter2_type, 1 }, .{ .filter2_cutoff, 900 }, .{ .filter2_resonance, 0.6 }, .{ .filter_routing, 0 } }, .turn = .{ .at = 15, .id = .filter_routing, .to = 2 } },
        .{ .name = "filter 2 from the right to behind in this block", .set = &.{ .{ .filter2_type, 1 }, .{ .filter2_cutoff, 900 }, .{ .filter2_resonance, 0.6 }, .{ .filter_routing, 2 } }, .turn = .{ .at = 0, .id = .filter_routing, .to = 0 } },
        .{ .name = "the same, a block before", .set = &.{ .{ .filter2_type, 1 }, .{ .filter2_cutoff, 900 }, .{ .filter2_resonance, 0.6 }, .{ .filter_routing, 2 } }, .turn = .{ .at = 15, .id = .filter_routing, .to = 0 } },
    };
    const FIRST = 40;
    const BLOCKS = 24;
    var held = true;
    for (cases) |case| {
        var engines: [2]*Engine = undefined;
        var made: usize = 0;
        defer for (engines[0..made]) |e| destroy_test_engine(e);
        for (&engines) |*e| {
            e.* = try create_test_engine();
            made += 1;
            const state = &e.*.param_state;
            // Quiet: the curves of the filters are straight there, and a
            // filter in the middle and two at the sides are the same.
            for ([_]ID{ .osc1_level, .osc1_pan, .env_sustain, .drift_amount, .filter_cutoff, .filter_resonance }, [_]f64{ 0.01, -0.6, 1.0, 0.0, 700.0, 0.7 }) |id, value| state.set_param(id, value);
            for (case.set) |pair| state.set_param(pair[0], pair[1]);
            var l: [BLOCK_SIZE]f32 = undefined;
            var r: [BLOCK_SIZE]f32 = undefined;
            for (0..200) |_| e.*.process(&l, &r, BLOCK_SIZE);
            e.*.handle_midi_event(&[_]u8{ 0x90, 45, 100 });
            for (0..FIRST) |_| e.*.process(&l, &r, BLOCK_SIZE);
        }
        var out: [2][2][BLOCKS * BLOCK_SIZE]f32 = undefined;
        for (0..BLOCKS) |b| {
            // To the sides, back, and to the sides again.
            engines[1].param_state.set_param(.osc3_uni_count, if (b < 8 or b >= 16) 2.0 else 1.0);
            if (case.turn) |turn| if (turn.at == b) for (engines) |e| e.param_state.set_param(turn.id, turn.to);
            for (engines, &out) |e, *o| render_bus(e, o[0][b * BLOCK_SIZE ..][0..BLOCK_SIZE], o[1][b * BLOCK_SIZE ..][0..BLOCK_SIZE]);
        }
        var apart: [2]f64 = undefined;
        for (&apart, out[0], out[1]) |*db, a, b| {
            var most: f64 = 0.0;
            for (a, b) |x, y| most = @max(most, @abs(@as(f64, x) - y));
            db.* = 20.0 * @log10(@max(most, 1.0e-12) / rms_of(&a));
        }
        // The largest difference anywhere, under what the noise of a click
        // is heard at beside a tone.
        const fine = apart[0] < -60.0 and apart[1] < -60.0;
        std.debug.print("\n  two sides under a held note, {s}: left {d:.1} dB, right {d:.1} dB{s}\n", .{ case.name, apart[0], apart[1], if (fine) "" else " <-- apart" });
        held = held and fine;
    }
    try std.testing.expect(held);
}

test "a voice with one side and one with two sound alike at full resonance and level, through every filter, standing and swept, in the middle and beside it" {
    // The two ways a voice goes through its filter are written apart, and a
    // change to one of them alone is seen only here: where a filter sounds by
    // itself, and loud, so that what holds its level counts. In the test above
    // it is quiet, and every filter straight. A unison of oscillator 3 at no
    // level gives the voice its second side; both sides are the one. The place
    // of an oscillator is a gain in front of the filter with two sides and
    // behind it with one, and the filter hears the same all the same: with two
    // sides beside the middle as well, the louder of them.
    const Case = struct { type: voice.FilterAlgorithm, mode: filter.Mode = .lp };
    const cases = [_]Case{
        .{ .type = .svf },                   .{ .type = .svf, .mode = .hp },
        .{ .type = .svf, .mode = .bp },      .{ .type = .svf, .mode = .notch },
        .{ .type = .svf, .mode = .peak },    .{ .type = .svf, .mode = .shelf },
        .{ .type = .svf, .mode = .allpass }, .{ .type = .ladder },
        .{ .type = .comb },                  .{ .type = .formant },
        .{ .type = .phaser },                .{ .type = .diode },
        .{ .type = .k35 },                   .{ .type = .sallen_key },
    };
    const BLOCKS = 60;
    var held = true;
    for (cases) |case| for ([_]bool{ false, true, false }, [_]f64{ 0.0, 0.0, -0.6 }) |sweep, place| {
        var out: [2][2][BLOCKS * BLOCK_SIZE]f32 = undefined;
        for (&out, [_]f64{ 1.0, 2.0 }) |*o, count| {
            const eng = try create_test_engine();
            defer destroy_test_engine(eng);
            const state = &eng.param_state;
            for ([_]param.ParamID{ .osc1_engine, .osc1_level, .env_sustain, .drift_amount, .filter_cutoff, .filter_resonance }, [_]f64{ 1.0, 1.0, 1.0, 0.0, 700.0, 1.0 }) |id, value| state.set_param(id, value);
            state.set_param(.filter_type, @floatFromInt(@intFromEnum(case.type)));
            state.set_param(.filter_sub_mode, @floatFromInt(@intFromEnum(case.mode)));
            state.set_param(.osc3_uni_count, count);
            state.set_param(.osc1_pan, place);
            var l: [BLOCK_SIZE]f32 = undefined;
            var r: [BLOCK_SIZE]f32 = undefined;
            for (0..60) |_| eng.process(&l, &r, BLOCK_SIZE);
            eng.handle_midi_event(&[_]u8{ 0x90, 45, 100 });
            for (0..BLOCKS) |b| {
                if (sweep) state.set_param(.filter_cutoff, 300.0 + 60.0 * @as(f64, @floatFromInt(b)));
                render_bus(eng, o[0][b * BLOCK_SIZE ..][0..BLOCK_SIZE], o[1][b * BLOCK_SIZE ..][0..BLOCK_SIZE]);
            }
        }
        const level = rms_of(&out[0][0]);
        var most: f64 = 0.0;
        for (out[0], out[1], 0..) |one, two, side| {
            // The quieter side is driven less.
            if (side == 1 and place != 0.0) continue;
            for (one, two) |x, y| most = @max(most, @abs(@as(f64, x) - y));
        }
        const apart = 20.0 * @log10(@max(most, 1.0e-12) / level);
        // The same steps, but the gain of the place is taken in single
        // precision in front of the filter or behind it, and a filter that
        // sounds by itself carries that rounding on: what is left of it.
        const fine = level > 0.001 and apart < -100.0;
        std.debug.print("\n  one side and two, {s} {s}{s}: {d:.1} dB apart, level {d:.4}{s}\n", .{ @tagName(case.type), if (case.type == .svf) @tagName(case.mode) else "", if (sweep) ", swept" else if (place != 0.0) ", to the left" else "", apart, level, if (fine) "" else " <-- apart" });
        held = held and fine;
    };
    try std.testing.expect(held);
}

test "a voice with two sides carried from the left to the right has no step under a ringing ladder" {
    // What its louder side is divided by in front of the filters and
    // multiplied with behind them moves with the place, turns round in the
    // middle, and has to cancel at every sample: taken block by block, the
    // sound would jump behind the filter, where nothing smooths it. A sine and
    // what the ladder adds to it have next to nothing in their fourth
    // difference; a step is all in it. In whole blocks, and in blocks that a
    // note cuts behind their first sample: the way is as long.
    const BLOCKS = 200;
    const rest = 20;
    for ([_]bool{ false, true, false, true }, [_]usize{ 0, 0, 1, 1 }) |to_and_fro, cut| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        const state = &eng.param_state;
        for ([_]param.ParamID{ .osc1_engine, .osc1_level, .osc3_uni_count, .env_sustain, .drift_amount, .filter_cutoff, .filter_resonance, .osc1_pan }, [_]f64{ 0.0, 1.0, 2.0, 1.0, 0.0, 1500.0, 0.9, -1.0 }) |id, value| state.set_param(id, value);
        state.set_param(.filter_type, @floatFromInt(@intFromEnum(voice.FilterAlgorithm.ladder)));
        var out: [2][BLOCKS * BLOCK_SIZE]f32 = undefined;
        for (0..60) |_| eng.process(out[0][0..BLOCK_SIZE], out[1][0..BLOCK_SIZE], BLOCK_SIZE);
        eng.handle_midi_event(&[_]u8{ 0x90, 45, 100 });
        for (0..100) |_| render_bus(eng, out[0][0..BLOCK_SIZE], out[1][0..BLOCK_SIZE]);
        for (0..BLOCKS) |b| {
            // Half a second across, or about the middle again and again.
            const along = @as(f64, @floatFromInt(std.math.clamp(b, rest, BLOCKS - rest) - rest)) / (BLOCKS - 2 * rest);
            state.set_param(.osc1_pan, if (to_and_fro) -@cos(std.math.tau * 4.0 * along) else 2.0 * along - 1.0);
            var buses: OutputBuses = .{};
            var at = b * BLOCK_SIZE;
            for ([_]usize{ cut, BLOCK_SIZE - cut }) |frames| if (frames > 0) {
                eng.process_multi(&buses, @intCast(frames));
                for (&out, &buses.buses[0]) |*side, *bus| @memcpy(side[at..][0..frames], bus[0..frames]);
                at += frames;
            };
        }
        for (&out, [_][]const u8{ "left", "right" }) |*side, name| {
            var peak: f32 = 0.0;
            var bend: f32 = 0.0;
            for (side) |x| peak = @max(peak, @abs(x));
            for (4..side.len) |i| bend = @max(bend, @abs(side[i] - 4.0 * side[i - 1] + 6.0 * side[i - 2] - 4.0 * side[i - 3] + side[i - 4]));
            const db = 20.0 * @log10(bend / peak);
            std.debug.print("\n  carried {s}{s}, {s}: fourth difference {d:.1} dB, peak {d:.3}\n", .{ if (to_and_fro) "to and fro" else "across", if (cut > 0) ", cut" else "", name, db, peak });
            // What is left is the place itself, a step a block in front of the
            // filter, which smooths it: -90 dB across and -72 to and fro,
            // as without the factors. A step a block as well they were at
            // -34 and -12, on straight lines and with a corner in the middle
            // at -73 and -52.
            try std.testing.expect(peak > 0.05 and db < @as(f32, if (to_and_fro) -65.0 else -80.0));
        }
    }
}

test "filter: 64 voices through the ladder at full resonance stay at full scale, with the drive and without, as through the SVF" {
    // The ladder has no limiter of its own: a voice has room for what its
    // resonance makes, and the output stage holds the sum.
    var left: [BLOCK_SIZE]f32 = undefined;
    var right: [BLOCK_SIZE]f32 = undefined;
    for ([_]f64{ 0.0, 1.0 }) |drive| for ([_]f64{ 60.0, 250.0, 1000.0, 4000.0, 16_000.0 }) |cutoff| {
        var one: [2]f64 = undefined;
        var all: [2]f64 = undefined;
        for ([_]f64{ 0, 1 }, &one, &all) |kind, *alone, *together| {
            for ([_]u7{ 1, 64 }, [_]*f64{ alone, together }) |voices, most| {
                const eng = try test_support.setup_bench_engine(voices);
                defer destroy_test_engine(eng);
                const state = &eng.param_state;
                state.set_param(.env_sustain, 1.0);
                state.set_param(.filter_type, kind);
                state.set_param(.filter_cutoff, cutoff);
                state.set_param(.filter_resonance, 1.0);
                state.set_param(.filter_drive, drive);
                most.* = 0.0;
                for (0..750) |_| {
                    eng.process(&left, &right, BLOCK_SIZE);
                    for (left, right) |l, r| {
                        try std.testing.expect(std.math.isFinite(l) and std.math.isFinite(r));
                        most.* = @max(most.*, @abs(l), @abs(r));
                    }
                }
            }
        }
        std.debug.print("\n[ladder] drive {d}, cutoff {d:.0} Hz, full resonance: one voice at most {d:.3} (SVF {d:.3}), 64 voices {d:.3} (SVF {d:.3})\n", .{ drive, cutoff, one[1], one[0], all[1], all[0] });
        // One voice is far from the stage, 64 at full scale.
        try std.testing.expect(one[1] < 0.5);
        try std.testing.expect(all[1] <= 1.0);
    };
}

/// How much more sharply a held sine of `hz` bends at its worst place than it does around it, each bend held against the
/// size of the sine at that sample: 1 where nothing happens. Windows of 4 ms, each against the middle of those 50 ms
/// about it (a drive adds partials, and they bend too).
fn sharpest_bend(x: []const f32, hz: f64, rate: f64) f64 {
    const size: usize = @intFromFloat(0.004 * rate);
    var tops: [2048]f64 = undefined;
    const count = @min(tops.len, (x.len - 2) / size);
    const quarter = 2.0 * @sin(2.0 * std.math.pi * hz / rate);
    for (tops[0..count], 0..) |*top, w| {
        top.* = 0.0;
        for (1 + w * size..1 + (w + 1) * size) |i| {
            const beside = (@as(f64, x[i + 1]) - x[i - 1]) / quarter;
            const size_here = @sqrt(@as(f64, x[i]) * x[i] + beside * beside);
            top.* = @max(top.*, @abs(@as(f64, x[i + 1]) - 2.0 * @as(f64, x[i]) + x[i - 1]) / size_here);
        }
    }
    var worst: f64 = 0.0;
    for (0..count) |w| {
        var near: [25]f64 = undefined;
        const from = w -| 12;
        const to = @min(count, w + 13);
        @memcpy(near[0 .. to - from], tops[from..to]);
        std.mem.sort(f64, near[0 .. to - from], {}, std.sort.asc(f64));
        worst = @max(worst, tops[w] / near[(to - from) / 2]);
    }
    return worst;
}

test "filter: the first step of a knob under a held sine makes no kink, wherever in the wave it falls, both filters" {
    const Control = struct { id: param.ParamID, rest: f64, step: f64 };
    // A step: a 59th of the knob's ride, as from a hand or a host.
    const controls = [_]Control{
        .{ .id = .filter_cutoff, .rest = 1000.0, .step = 132.0 },
        .{ .id = .filter_resonance, .rest = 0.0, .step = 0.0161 },
        .{ .id = .filter_drive, .rest = 0.0, .step = 0.01525 },
        .{ .id = .filter_drive, .rest = 0.3, .step = 0.01525 },
        .{ .id = .filter_morph, .rest = 0.0, .step = 0.017 },
        .{ .id = .filter2_cutoff, .rest = 1000.0, .step = 132.0 },
        .{ .id = .filter2_resonance, .rest = 0.0, .step = 0.0161 },
        .{ .id = .filter2_drive, .rest = 0.0, .step = 0.01525 },
        .{ .id = .filter2_drive, .rest = 0.3, .step = 0.01525 },
        .{ .id = .osc1_warp1_amount, .rest = 0.0, .step = 0.017 },
        .{ .id = .osc1_warp1_amount, .rest = 0.3, .step = 0.017 },
    };
    var failed = false;
    for (controls) |c| {
        var worst: f64 = 0.0;
        var least: f64 = std.math.inf(f64);
        for (0..24) |phase| {
            const eng = try test_support.sine_test_engine(0);
            defer destroy_test_engine(eng);
            eng.param_state.set_param(.filter_bypass, 0.0);
            eng.param_state.set_param(.filter_cutoff, 1000.0);
            eng.param_state.set_param(.filter_resonance, 0.3);
            if (@intFromEnum(c.id) >= @intFromEnum(param.ParamID.filter2_type) and c.id != .filter_drive) {
                eng.param_state.set_param(.filter2_type, 1.0);
                eng.param_state.set_param(.filter2_cutoff, 1000.0);
            }
            if (c.id == .osc1_warp1_amount) eng.param_state.set_param(.osc1_warp1_mode, 1.0);
            eng.param_state.set_param(c.id, c.rest);
            eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
            var left: [(60 + 24 + 64) * BLOCK_SIZE]f32 = undefined;
            var right: [(60 + 24 + 64) * BLOCK_SIZE]f32 = undefined;
            const at = (60 + phase) * BLOCK_SIZE;
            const end = at + 64 * BLOCK_SIZE;
            render_bus(eng, left[0..at], right[0..at]);
            eng.param_state.set_param(c.id, c.rest + c.step);
            render_bus(eng, left[at..end], right[at..end]);
            const bend = sharpest_bend(left[at - 24 * BLOCK_SIZE .. end], 261.6255653, eng.sample_rate);
            worst = @max(worst, bend);
            least = @min(least, bend);
        }
        std.debug.print("\n[knob] {s} from {d}: sharpest bend {d:.3} at the worst of 24 places, {d:.3} at the best\n", .{ @tagName(c.id), c.rest, worst, least });
        if (worst > 1.15) failed = true;
    }
    try std.testing.expect(!failed);
}

test "filter offset: a note that begins driven after a silence has the blocker whole from its first block, whatever the filter; one driven on its way has not" {
    for ([_]param.ParamID{ .filter_drive, .filter2_drive }, [_]param.ParamID{ .filter_type, .filter2_type }) |drive, kind_of| for (0..8) |kind| {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        eng.param_state.set_param(.env_release, 0.001);
        eng.param_state.set_param(kind_of, @floatFromInt(kind));
        const offset = &eng.part_at(0).driven_offset;
        var left: [200 * BLOCK_SIZE]f32 = undefined;
        var right: [200 * BLOCK_SIZE]f32 = undefined;
        // A note without the drive, then silence: the engine rests.
        eng.handle_midi_event(&[_]u8{ 0x90, 48, 100 });
        render_bus(eng, left[0 .. 4 * BLOCK_SIZE], right[0 .. 4 * BLOCK_SIZE]);
        eng.handle_midi_event(&[_]u8{ 0x80, 48, 0 });
        render_bus(eng, &left, &right);
        try std.testing.expect(!eng.voice_manager.any_active() and !offset.awake);
        eng.param_state.set_param(drive, 0.4);
        eng.handle_midi_event(&[_]u8{ 0x90, 48, 100 });
        render_bus(eng, left[0..BLOCK_SIZE], right[0..BLOCK_SIZE]);
        // Filter 2 of type 0 is off, and its drive still wakes the blocker, as before.
        try std.testing.expect(offset.awake and offset.up == 1.0);
    };
    // The drive turned up from 0 under the note: the corner rises.
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    var left: [4 * BLOCK_SIZE]f32 = undefined;
    var right: [4 * BLOCK_SIZE]f32 = undefined;
    eng.handle_midi_event(&[_]u8{ 0x90, 48, 100 });
    render_bus(eng, &left, &right);
    eng.param_state.set_param(.filter_drive, 0.4);
    render_bus(eng, left[0..BLOCK_SIZE], right[0..BLOCK_SIZE]);
    const offset = &eng.part_at(0).driven_offset;
    try std.testing.expect(offset.awake and offset.up > 0.0 and offset.up < 1.0);
}
