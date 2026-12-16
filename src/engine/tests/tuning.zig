//! The engine's tests: the tuning (#535, microtuning.zig). A key sounds at
//! the frequency the tuning gives it, measured on the rendered output; the
//! reference moves every key; a mono glide runs between tuned pitches; a
//! key a mapping leaves out is silent; standard tuning renders as before.
//! On main before #535 the tuning was not connected: every key played 12-TET.

const std = @import("std");
const param = @import("../param.zig");
const microtuning = @import("../microtuning.zig");

const engine_zig = @import("../engine.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;

const test_support = @import("support.zig");
const create_test_engine = test_support.create_test_engine;
const destroy_test_engine = test_support.destroy_test_engine;
const render_bus = test_support.render_bus;
const rms_of = test_support.rms_of;

const FS: f64 = 44100.0;
const testing = std.testing;

fn set(eng: *Engine, id: param.ParamID, value: f64) void {
    eng.param_state.set_param(id, value);
}

/// A sine voice, its filter open, its amp envelope quick and full.
fn sine_engine() !*Engine {
    const eng = try create_test_engine();
    set(eng, .osc1_engine, 0.0);
    set(eng, .filter_cutoff, 20000.0);
    set(eng, .env_attack, 0.001);
    set(eng, .env_sustain, 1.0);
    set(eng, .env_release, 0.01);
    return eng;
}

fn settle(eng: *Engine) void {
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    render_bus(eng, &l, &r);
}

fn note_on(eng: *Engine, key: u8) void {
    eng.handle_midi_event(&[_]u8{ 0x90, key, 100 });
}

fn note_off(eng: *Engine, key: u8) void {
    eng.handle_midi_event(&[_]u8{ 0x80, key, 0 });
}

fn load(eng: *Engine, name: []const u8) !void {
    const def = microtuning.factory(name) orelse return error.TestUnexpectedResult;
    eng.tuning.store.set(&def);
}

/// The frequency of a recorded sine from its rising zero crossings, each
/// placed between its two samples: over a third of a second the error is
/// far below a hundredth of a cent.
fn measured_hz(samples: []const f32) f64 {
    var first: ?f64 = null;
    var last: f64 = 0.0;
    var periods: usize = 0;
    var i: usize = 1;
    while (i < samples.len) : (i += 1) {
        const a = samples[i - 1];
        const b = samples[i];
        if (a < 0.0 and b >= 0.0) {
            const at = @as(f64, @floatFromInt(i - 1)) + @as(f64, a) / (@as(f64, a) - @as(f64, b));
            if (first == null) first = at else periods += 1;
            last = at;
        }
    }
    const start = first orelse return 0.0;
    if (periods == 0) return 0.0;
    return @as(f64, @floatFromInt(periods)) * FS / (last - start);
}

fn cents(a: f64, b: f64) f64 {
    return 1200.0 * std.math.log2(a / b);
}

/// Strike a key, let it settle, record a third of a second.
fn sound_of(eng: *Engine, key: u8, out: []f32) void {
    note_on(eng, key);
    var skip_l: [BLOCK_SIZE * 16]f32 = undefined;
    var skip_r: [BLOCK_SIZE * 16]f32 = undefined;
    render_bus(eng, &skip_l, &skip_r);
    var right: [BLOCK_SIZE * 120]f32 = undefined;
    render_bus(eng, out, right[0..out.len]);
}

test "tuning: 19-EDO plays each key one 19th of an octave apart, A4 at 440 Hz (#535)" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    try load(eng, "19-EDO");
    settle(eng);
    var rec: [BLOCK_SIZE * 120]f32 = undefined;
    sound_of(eng, 70, &rec);
    try testing.expect(rms_of(&rec) > 0.05);
    const want = 440.0 * std.math.exp2(1.0 / 19.0);
    const got = measured_hz(&rec);
    try testing.expect(@abs(cents(got, want)) < 0.05);
    // Not the 12-TET A#4 (466.16 Hz): 41 cents away.
    try testing.expect(@abs(cents(got, 466.1637615)) > 30.0);
}

test "tuning: just intonation on C plays the fifth as 3/2 of C4 = 264 Hz (#535)" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    try load(eng, "Just 5-limit");
    settle(eng);
    var rec: [BLOCK_SIZE * 120]f32 = undefined;
    sound_of(eng, 67, &rec);
    try testing.expect(rms_of(&rec) > 0.05);
    try testing.expect(@abs(cents(measured_hz(&rec), 396.0)) < 0.05);
}

test "tuning: the reference A4 = 432 Hz moves standard tuning by 31.77 cents (#535)" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    set(eng, .tuning_ref_hz, 432.0);
    settle(eng);
    var rec: [BLOCK_SIZE * 120]f32 = undefined;
    sound_of(eng, 69, &rec);
    try testing.expect(rms_of(&rec) > 0.05);
    try testing.expect(@abs(cents(measured_hz(&rec), 432.0)) < 0.05);
    note_off(eng, 69);
    settle(eng);
    sound_of(eng, 60, &rec);
    try testing.expect(@abs(cents(measured_hz(&rec), 261.6255653 * 432.0 / 440.0)) < 0.05);
}

test "tuning: a mono glide ends on the tuned pitch of its key and passes between the two (#535)" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    try load(eng, "19-EDO");
    set(eng, .voice_mode, 1.0); // mono
    set(eng, .glide_time, 0.05);
    settle(eng);
    var rec: [BLOCK_SIZE * 120]f32 = undefined;
    sound_of(eng, 69, &rec);
    // Legato to two steps up: the glide runs 50 ms.
    note_on(eng, 71);
    var mid_l: [BLOCK_SIZE * 8]f32 = undefined;
    var mid_r: [BLOCK_SIZE * 8]f32 = undefined;
    render_bus(eng, &mid_l, &mid_r);
    const passing = measured_hz(mid_l[BLOCK_SIZE * 2 .. BLOCK_SIZE * 8]);
    var skip_l: [BLOCK_SIZE * 32]f32 = undefined;
    var skip_r: [BLOCK_SIZE * 32]f32 = undefined;
    render_bus(eng, &skip_l, &skip_r);
    var end_r: [BLOCK_SIZE * 120]f32 = undefined;
    render_bus(eng, &rec, &end_r);
    try testing.expect(rms_of(&rec) > 0.05);
    const target = 440.0 * std.math.exp2(2.0 / 19.0);
    try testing.expect(@abs(cents(measured_hz(&rec), target)) < 0.05);
    try testing.expect(passing > 440.5 and passing < target - 0.5);
}

test "tuning: a poly glide sets off from the tuned pitch of the note before, not from its key number" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    try load(eng, "19-EDO");
    set(eng, .glide_time, 1.0);
    settle(eng);
    // Key 88 is an octave above A4 in 19-EDO, 19 semitones by its number.
    var rec: [BLOCK_SIZE * 120]f32 = undefined;
    sound_of(eng, 88, &rec);
    try testing.expect(@abs(cents(measured_hz(&rec), 880.0)) < 0.05);
    note_off(eng, 88);
    var skip: [2][BLOCK_SIZE * 40]f32 = undefined;
    render_bus(eng, &skip[0], &skip[1]);
    note_on(eng, 69);
    // The first 12 ms of a glide of a second: still close to where it began.
    var start: [2][BLOCK_SIZE * 4]f32 = undefined;
    render_bus(eng, &start[0], &start[1]);
    const first = measured_hz(&start[0]);
    std.debug.print("  the glide begins at {d:.1} Hz, the note before it sounded at 880.0\n", .{first});
    try testing.expect(rms_of(&start[0]) > 0.01);
    try testing.expect(@abs(cents(first, 880.0)) < 100.0);
}

test "tuning: a key the keyboard mapping leaves out is silent, the mapped keys play (#535)" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    const scl = "C major\n7\n9/8\n5/4\n4/3\n3/2\n5/3\n15/8\n2/1\n";
    const kbm = "12\n0\n127\n60\n69\n440.0\n7\n0\nx\n1\nx\n2\n3\nx\n4\nx\n5\nx\n6\n";
    const def = try microtuning.definition_of(scl, kbm, "major.scl", "white.kbm", .text);
    eng.tuning.store.set(&def);
    settle(eng);
    var rec: [BLOCK_SIZE * 120]f32 = undefined;
    sound_of(eng, 61, &rec);
    try testing.expectEqual(@as(f64, 0.0), rms_of(&rec));
    sound_of(eng, 62, &rec);
    try testing.expect(rms_of(&rec) > 0.05);
    try testing.expect(@abs(cents(measured_hz(&rec), 264.0 * 9.0 / 8.0)) < 0.05);
}

test "tuning: back to 12-TET renders sample for sample what an engine that never had a tuning renders (#535)" {
    const plain = try sine_engine();
    defer destroy_test_engine(plain);
    const back = try sine_engine();
    defer destroy_test_engine(back);
    try load(back, "Werckmeister III");
    settle(back);
    back.tuning.store.set(null);
    settle(plain);
    settle(back);
    var a: [BLOCK_SIZE * 120]f32 = undefined;
    var b: [BLOCK_SIZE * 120]f32 = undefined;
    sound_of(plain, 64, &a);
    sound_of(back, 64, &b);
    try testing.expect(rms_of(&a) > 0.05);
    try testing.expectEqualSlices(f32, &a, &b);
    try testing.expect(back.tuning.keys.standard);
}

test "tuning: a sounding note keeps its pitch when the tuning changes; the next note takes the new one (#535)" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    settle(eng);
    var rec: [BLOCK_SIZE * 120]f32 = undefined;
    sound_of(eng, 64, &rec);
    try load(eng, "Just 5-limit");
    var right: [BLOCK_SIZE * 120]f32 = undefined;
    render_bus(eng, &rec, &right);
    try testing.expect(@abs(cents(measured_hz(&rec), 329.6275569)) < 0.05);
    note_off(eng, 64);
    settle(eng);
    sound_of(eng, 64, &rec);
    try testing.expect(@abs(cents(measured_hz(&rec), 264.0 * 1.25)) < 0.05);
}
