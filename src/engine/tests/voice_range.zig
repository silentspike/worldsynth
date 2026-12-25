//! The engine's tests: what a voice has of its own (#541) — velocity in the
//! matrix for each voice, the filter and the mod envelope, mono, legato and
//! glide, MPE and the host's note expressions, velocity to 14 bits.
//! Each test fails on main as it was (712a38a): there a chord had one
//! velocity, no voice had a filter envelope, every note took a voice of its
//! own, the channels of MIDI were one and a host's expressions went nowhere.

const std = @import("std");
const param = @import("../param.zig");
const vm = @import("../../dsp/voice_manager.zig");
const voice = @import("../../dsp/voice.zig");
const clap_note_mod = @import("../../io/clap_note_mod.zig");
const voice_mod = @import("../voice_mod.zig");
const mpe = @import("../mpe.zig");

const engine_zig = @import("../engine.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;

const test_support = @import("support.zig");
const create_test_engine = test_support.create_test_engine;
const destroy_test_engine = test_support.destroy_test_engine;
const render_bus = test_support.render_bus;
const sine_level = test_support.sine_level;
const rms_of = test_support.rms_of;
const steepest_step = test_support.steepest_step;

const FS: f64 = 44100.0;

fn set(eng: *Engine, id: param.ParamID, value: f64) void {
    eng.param_state.set_param(id, value);
}

fn route(eng: *Engine, slot: usize, source: f64, target: f64, amount: f64) void {
    const base = param.MOD_MATRIX_BASE + slot * param.MOD_MATRIX_SLOT_STRIDE;
    set(eng, @enumFromInt(base), source);
    set(eng, @enumFromInt(base + 1), target);
    set(eng, @enumFromInt(base + 2), amount);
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

/// One block: what was set before is taken (the engine reads a parameter
/// at the start of a block; a note before it plays as the controls were).
fn settle(eng: *Engine) void {
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    render_bus(eng, &l, &r);
}

fn note(eng: *Engine, channel: u8, key: u8, velocity: u8) void {
    eng.handle_midi_event(&[_]u8{ 0x90 | channel, key, velocity });
}

fn off(eng: *Engine, channel: u8, key: u8) void {
    eng.handle_midi_event(&[_]u8{ 0x80 | channel, key, 0 });
}

fn render(eng: *Engine, out: []f32) void {
    const right = std.testing.allocator.alloc(f32, out.len) catch unreachable;
    defer std.testing.allocator.free(right);
    render_bus(eng, out, right);
}

fn db(x: f64) f64 {
    return 20.0 * std.math.log10(x);
}

/// The frequency of a sine in a recording: its upward zero crossings,
/// placed between the samples, over the time between the first and the last.
fn sine_freq(samples: []const f32) f64 {
    var first: ?f64 = null;
    var last: f64 = 0.0;
    var count: usize = 0;
    for (samples[0 .. samples.len - 1], samples[1..], 0..) |a, b, i| {
        if (a < 0.0 and b >= 0.0) {
            const at = @as(f64, @floatFromInt(i)) + @as(f64, a) / (@as(f64, a) - @as(f64, b));
            if (first == null) first = at;
            last = at;
            count += 1;
        }
    }
    if (count < 2) return 0.0;
    return @as(f64, @floatFromInt(count - 1)) * FS / (last - first.?);
}

/// How far a sine in `rec` strays in phase from one whose frequency is
/// `hz(k)` at sample k: the recording against that sine in Hann windows of
/// 512 samples, every 256, the largest change of its angle from the first
/// window's (radians). A constant offset of phase cancels.
fn phase_drift(rec: []const f32, span: usize, comptime hz: fn (usize) f64) f64 {
    const win: usize = 512;
    var phase: f64 = 0.0;
    const phases = std.testing.allocator.alloc(f64, span) catch unreachable;
    defer std.testing.allocator.free(phases);
    for (phases, 0..) |*p, k| {
        phase += 2.0 * std.math.pi * hz(k) / FS;
        p.* = phase;
    }
    var first: ?f64 = null;
    var last: f64 = 0.0;
    var worst: f64 = 0.0;
    var at: usize = 0;
    while (at + win <= span) : (at += win / 2) {
        var re: f64 = 0.0;
        var im: f64 = 0.0;
        for (0..win) |j| {
            const w = 0.5 - 0.5 * @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(win)));
            const x = w * @as(f64, rec[at + j]);
            re += x * @cos(phases[at + j]);
            im -= x * @sin(phases[at + j]);
        }
        var angle = std.math.atan2(im, re);
        if (first) |_| {
            // Unwrapped against the window before.
            while (angle - last > std.math.pi) angle -= 2.0 * std.math.pi;
            while (angle - last < -std.math.pi) angle += 2.0 * std.math.pi;
        } else first = angle;
        last = angle;
        worst = @max(worst, @abs(angle - first.?));
    }
    return worst;
}

fn active_voices(eng: *Engine) usize {
    var n: usize = 0;
    for (&eng.voice_pool.hot) |*chunk| {
        for (chunk.active) |a| n += @intFromBool(a);
    }
    return n;
}

// ── Velocity ──────────────────────────────────────────────────────────

test "voice range: in a chord each voice has its own velocity in the matrix (#541)" {
    // Saw through a low pass at 300 Hz, Velocity → Cutoff 4 octaves: the
    // note struck at 127 opens to 4800 Hz, the one at 30 closes to 69 Hz.
    // Before, both took the velocity of the note struck last.
    const solo_a = blk: {
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        set(eng, .filter_cutoff, 300.0);
        route(eng, 0, 4.0, 0.0, 4.0);
        note(eng, 0, 48, 127);
        var rec: [16384]f32 = undefined;
        render(eng, &rec);
        break :blk sine_level(rec[8192..], 130.8128 * 8.0);
    };
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    set(eng, .filter_cutoff, 300.0);
    route(eng, 0, 4.0, 0.0, 4.0);
    note(eng, 0, 48, 127);
    note(eng, 0, 55, 30);
    var rec: [16384]f32 = undefined;
    render(eng, &rec);
    // The 8th partial of the loud note (1046.5 Hz; the soft one has none there).
    const in_chord = sine_level(rec[8192..], 130.8128 * 8.0);
    try std.testing.expect(@abs(db(in_chord / solo_a)) < 0.5);
    // The soft note's 7th partial (1372 Hz, 64 Hz from the loud note's 10th)
    // lies more than 4 octaves over its cutoff.
    const soft_partial = sine_level(rec[8192..], 195.9977 * 7.0);
    try std.testing.expect(db(soft_partial / in_chord) < -40.0);
}

test "voice range: the velocity curve and the velocity's share of the level" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    set(eng, .vel_curve, 1.0);
    set(eng, .vel_amp, 0.5);
    settle(eng);
    note(eng, 0, 60, 64);
    var rec: [BLOCK_SIZE]f32 = undefined;
    render(eng, &rec);
    const want: f32 = 0.5 + 0.5 * std.math.pow(f32, 64.0 / 127.0, 0.25);
    var found = false;
    for (&eng.voice_pool.hot) |*chunk| {
        for (chunk.active, chunk.amplitude) |a, amp| {
            if (!a) continue;
            try std.testing.expectApproxEqRel(want, amp, 1e-6);
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "voice range: controller 88 gives the velocity fourteen bits" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    eng.handle_midi_event(&[_]u8{ 0xB0, 88, 0x55 });
    note(eng, 0, 60, 100);
    var rec: [BLOCK_SIZE]f32 = undefined;
    render(eng, &rec);
    const want: f32 = @as(f32, @floatFromInt((100 << 7) | 0x55)) / 16383.0;
    for (&eng.voice_pool.hot) |*chunk| {
        for (chunk.active, chunk.amplitude) |a, amp| {
            if (a) try std.testing.expectApproxEqRel(want, amp, 1e-6);
        }
    }
}

// ── Envelopes ─────────────────────────────────────────────────────────

/// |H| of the voice's SVF low pass for a sine of `hz` under a cutoff of
/// `cutoff`, with the bilinear warp: at no resonance k = 2, 1 / (s + 1)^2,
/// so |H| = 1 / (1 + r^2).
fn svf_lp_gain(hz: f64, cutoff: f64) f64 {
    const r = @tan(std.math.pi * hz / FS) / @tan(std.math.pi * cutoff / FS);
    return 1.0 / (1.0 + r * r);
}

test "voice range: the filter envelope moves the cutoff as its formula says" {
    // A sine of 1046.5 Hz through the low pass; the envelope 4 octaves over
    // 250 Hz, a straight decay of 2 s to nothing: at 0.5 s the cutoff is
    // 2000 Hz, at 1.5 s 500 Hz. The level of the sine there is |H|.
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    set(eng, .filter_cutoff, 250.0);
    set(eng, .fenv_amount, 4.0);
    set(eng, .fenv_attack, 0.0005);
    set(eng, .fenv_decay, 2.0);
    set(eng, .fenv_sustain, 0.0);
    set(eng, .fenv_curve, 0.0);
    settle(eng);
    note(eng, 0, 84, 127);
    const total: usize = 72 * 1024;
    const rec = try std.testing.allocator.alloc(f32, total);
    defer std.testing.allocator.free(rec);
    render(eng, rec);
    const at = struct {
        fn level(r: []const f32, seconds: f64) f64 {
            const centre: usize = @intFromFloat(seconds * FS);
            return sine_level(r[centre - 1024 .. centre + 1024], 1046.502);
        }
    }.level;
    const measured = db(at(rec, 0.5) / at(rec, 1.5));
    const want = db(svf_lp_gain(1046.502, 2000.0) / svf_lp_gain(1046.502, 500.0));
    try std.testing.expectApproxEqAbs(want, measured, 0.3);
    // 12.5 dB; without the envelope both are the same.
    try std.testing.expect(want > 10.0);
}

test "voice range: the mod envelope on the pitch starts an octave up and falls back" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    set(eng, .menv_attack, 0.0005);
    set(eng, .menv_decay, 0.2);
    set(eng, .menv_sustain, 0.0);
    route(eng, 0, 15.0, 2.0, 6.0); // 6 × 200 cents: an octave at the top
    settle(eng);
    note(eng, 0, 57, 100);
    var rec: [32768]f32 = undefined;
    render(eng, &rec);
    // The first 10 ms: between 440 and 378 Hz (the envelope from 1 to 0.79);
    // after 0.5 s: 220 Hz.
    const early = sine_freq(rec[0..441]);
    const late = sine_freq(rec[22050..26460]);
    try std.testing.expect(early > 370.0);
    try std.testing.expectApproxEqRel(@as(f64, 220.0), late, 1e-3);
}

// ── Mono, legato, glide ───────────────────────────────────────────────

test "voice range: legato keeps one voice and glides from note to note in its time" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    set(eng, .voice_mode, 2.0);
    set(eng, .glide_time, 0.05);
    set(eng, .glide_curve, 0.0);
    settle(eng);
    note(eng, 0, 57, 100);
    var rec: [8192]f32 = undefined;
    render(eng, rec[0..4096]);
    note(eng, 0, 69, 100);
    render(eng, rec[4096..8192]);
    try std.testing.expectEqual(@as(usize, 1), active_voices(eng));
    // The whole way: a straight line in octaves from 220 to 440 Hz in 2205
    // samples (sample k sounds at the pitch of k/2205 of the way). The
    // recording against a sine that does exactly that keeps its phase: one
    // sample late is 2 pi 220 / 44100 = 0.031 rad, 38 samples 0.62 rad;
    // measured 0.005 rad.
    const Glide = struct {
        fn hz(k: usize) f64 {
            const x = @min(1.0, @as(f64, @floatFromInt(k)) / 2205.0);
            return 440.0 * std.math.pow(f64, 2.0, x - 1.0);
        }
    };
    const drift = phase_drift(rec[4096..], 2205 + 1024, Glide.hz);
    std.debug.print("\n[#541] legato glide 220 -> 440 Hz in 50 ms: {d:.4} rad from the exact phase\n", .{drift});
    try std.testing.expect(drift < 0.02);
    // After 60 ms it is there.
    try std.testing.expectApproxEqRel(@as(f64, 440.0), sine_freq(rec[4096 + 2700 .. 8192]), 1e-3);
    // Let go of the second key: back to the first, held (a trill).
    off(eng, 0, 69);
    var back: [8192]f32 = undefined;
    render(eng, &back);
    try std.testing.expectApproxEqRel(@as(f64, 220.0), sine_freq(back[4096..]), 1e-3);
}

test "voice range: mono starts the envelope again from its level, legato does not" {
    for ([_]f64{ 1.0, 2.0 }) |mode| {
        const eng = try sine_engine();
        defer destroy_test_engine(eng);
        set(eng, .voice_mode, mode);
        set(eng, .env_attack, 0.05);
        set(eng, .env_decay, 0.05);
        set(eng, .env_sustain, 0.3);
        settle(eng);
        note(eng, 0, 57, 127);
        var rec: [16384]f32 = undefined;
        render(eng, rec[0..8192]);
        const held = rms_of(rec[7168..8192]);
        note(eng, 0, 60, 127);
        render(eng, rec[8192..]);
        const after = rms_of(rec[8192 + 1500 .. 8192 + 2000]);
        if (mode == 1.0) {
            // Up again towards full (from 0.3 to 1 in 35 ms of attack).
            try std.testing.expect(db(after / held) > 6.0);
        } else {
            try std.testing.expectApproxEqAbs(@as(f64, 0.0), db(after / held), 0.3);
        }
        // From where it was: no dip at the change.
        try std.testing.expect(steepest_step(rec[8100..8300]) < 0.05);
    }
}

test "voice range: low and high priority hold their key" {
    for ([_]struct { prio: f64, keep: u8, other: u8 }{ .{ .prio = 1.0, .keep = 57, .other = 64 }, .{ .prio = 2.0, .keep = 64, .other = 57 } }) |c| {
        const eng = try sine_engine();
        defer destroy_test_engine(eng);
        set(eng, .voice_mode, 1.0);
        set(eng, .mono_priority, c.prio);
        settle(eng);
        note(eng, 0, c.keep, 100);
        var rec: [8192]f32 = undefined;
        render(eng, rec[0..4096]);
        note(eng, 0, c.other, 100);
        render(eng, rec[4096..]);
        const want = 440.0 * std.math.pow(f64, 2.0, (@as(f64, @floatFromInt(c.keep)) - 69.0) / 12.0);
        const other = 440.0 * std.math.pow(f64, 2.0, (@as(f64, @floatFromInt(c.other)) - 69.0) / 12.0);
        try std.testing.expectEqual(@as(usize, 1), active_voices(eng));
        try std.testing.expectApproxEqRel(want, sine_freq(rec[6000..]), 1e-3);
        try std.testing.expect(db(sine_level(rec[4096..], other) / sine_level(rec[4096..], want)) < -60.0);
    }
}

// ── MPE and the host's expressions ────────────────────────────────────

test "voice range: an MPE member channel bends its own note only" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    set(eng, .mpe_on, 1.0);
    settle(eng);
    note(eng, 1, 57, 100);
    note(eng, 2, 64, 100);
    var rec: [16384]f32 = undefined;
    render(eng, rec[0..4096]);
    // +2 semitones of 48 on channel 2.
    const value: u16 = 8192 + @as(u16, @intFromFloat(@round(8191.0 * 2.0 / 48.0)));
    eng.handle_midi_event(&[_]u8{ 0xE1, @intCast(value & 0x7F), @intCast(value >> 7) });
    render(eng, rec[4096..]);
    const moved = sine_level(rec[8192..], 220.0 * std.math.pow(f64, 2.0, 2.0 / 12.0));
    const stayed = sine_level(rec[8192..], 329.6276);
    const left_behind = sine_level(rec[8192..], 220.0);
    try std.testing.expect(db(left_behind / moved) < -40.0);
    try std.testing.expect(@abs(db(stayed / moved)) < 1.0);
}

test "voice range: reset all controllers takes the bend and the pressure of an MPE channel off its note and off its next" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    set(eng, .mpe_on, 1.0);
    settle(eng);
    var rec: [16384]f32 = undefined;
    note(eng, 1, 57, 100);
    for (0..2) |_| {
        // Two octaves up of the 48 semitones.
        eng.handle_midi_event(&[_]u8{ 0xE1, 0, 96 });
        eng.handle_midi_event(&[_]u8{ 0xD1, 100 });
        render(eng, &rec);
        try std.testing.expectApproxEqRel(@as(f64, 880.0), sine_freq(rec[8192..]), 2e-3);
        eng.handle_midi_event(&[_]u8{ 0xB1, 121, 0 });
        render(eng, &rec);
        try std.testing.expectApproxEqRel(@as(f64, 220.0), sine_freq(rec[8192..]), 1e-3);
        try std.testing.expectEqual(@as(f32, 0.0), eng.mpe.channels[1].pressure);
        // The next note of the channel, whose state the reset left behind.
        note(eng, 1, 57, 0);
        render(eng, &rec);
        note(eng, 1, 57, 100);
        render(eng, &rec);
        try std.testing.expectApproxEqRel(@as(f64, 220.0), sine_freq(rec[8192..]), 1e-3);
    }
}

test "voice range: the slide of an MPE channel rests when its device is gone, controller 74 of another channel does not" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    const rests = struct {
        fn of(e: anytype, channel: u8) void {
            e.handle_midi_event(&[_]u8{ 0xFF, mpe.SLIDE_RESTS, channel });
        }
    }.of;
    set(eng, .mpe_on, 1.0);
    settle(eng);
    note(eng, 1, 57, 100);
    eng.handle_midi_event(&[_]u8{ 0xB1, 74, 100 });
    eng.handle_midi_event(&[_]u8{ 0xB2, 74, 100 });
    settle(eng);
    const aside = eng.mpe.channels[2].slide;
    rests(eng, 1);
    try std.testing.expectEqual(@as(f32, 0.5), eng.mpe.channels[1].slide);
    try std.testing.expectEqual(aside, eng.mpe.channels[2].slide);
    for (eng.voice_mod.channel_of, 0..) |c, v| if (c == 2) try std.testing.expectEqual(@as(f32, 0.5), eng.voice_mod.voices[v].slide.target);

    // Channel 1 manages the zone: its controller 74 is a knob, learned here.
    const knob = @intFromEnum(param.ParamID.filter_resonance);
    eng.midi_learn.map_cc(74, knob, 0.0, 1.0);
    eng.handle_midi_event(&[_]u8{ 0xB0, 74, 127 });
    settle(eng);
    const turned = eng.param_state.latest_value(knob);
    try std.testing.expect(turned > 0.9);
    rests(eng, 0);
    settle(eng);
    try std.testing.expectEqual(turned, eng.param_state.latest_value(knob));
}

test "voice range: two MPE channels on one key are two notes, each ends on its own" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    set(eng, .mpe_on, 1.0);
    settle(eng);
    note(eng, 1, 60, 100);
    note(eng, 2, 60, 100);
    var rec: [2048]f32 = undefined;
    render(eng, &rec);
    try std.testing.expectEqual(@as(usize, 2), active_voices(eng));
    off(eng, 1, 60);
    render(eng, &rec);
    // The note of channel 2 has ended (a release of 10 ms), that of channel 3 is held.
    try std.testing.expectEqual(@as(usize, 1), active_voices(eng));
}

test "voice range: a host's tuning moves its note, its volume its level" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    eng.key_from_host(true, 57, 100, 7, 0);
    eng.key_from_host(true, 64, 100, 8, 0);
    var rec: [16384]f32 = undefined;
    render(eng, rec[0..2048]);
    const before = sine_level(rec[1024..2048], 329.6276);
    var ev = clap_note_mod.clap_event_note_expression_t{
        .header = .{ .size = @sizeOf(clap_note_mod.clap_event_note_expression_t), .time = 0, .space_id = 0, .type = clap_note_mod.CLAP_EVENT_NOTE_EXPRESSION, .flags = 0 },
        .expression_id = clap_note_mod.CLAP_NOTE_EXPRESSION_TUNING,
        .note_id = 7,
        .port_index = 0,
        .channel = 0,
        .key = 57,
        .value = 12.0,
    };
    clap_note_mod.handle_note_expression(&eng.voice_pool, &eng.voice_mod, &ev);
    ev.expression_id = clap_note_mod.CLAP_NOTE_EXPRESSION_VOLUME;
    ev.note_id = 8;
    ev.key = 64;
    ev.value = 0.5;
    clap_note_mod.handle_note_expression(&eng.voice_pool, &eng.voice_mod, &ev);
    render(eng, rec[2048..]);
    try std.testing.expect(sine_level(rec[8192..], 440.0) > 0.5 * sine_level(rec[8192..], 329.6276));
    try std.testing.expect(db(sine_level(rec[8192..], 220.0) / sine_level(rec[8192..], 440.0)) < -40.0);
    try std.testing.expectApproxEqAbs(db(0.5), db(sine_level(rec[8192..], 329.6276) / before), 0.2);
}

/// The pitch of a sine period by period, in cents from `hz`: how far up and
/// down it goes, and how often it comes up through `hz` in a second.
const Swing = struct { low: f64, high: f64, rate: f64 };

fn swing_of(x: []const f32, hz: f64) Swing {
    var got = Swing{ .low = 1e9, .high = -1e9, .rate = 0.0 };
    var before_at: ?f64 = null;
    var before_cents: f64 = 0.0;
    var first_up: ?f64 = null;
    var last_up: f64 = 0.0;
    var ups: f64 = 0.0;
    for (x[0 .. x.len - 1], x[1..], 0..) |a, b, i| {
        if (!(a < 0.0 and b >= 0.0)) continue;
        const at = @as(f64, @floatFromInt(i)) + @as(f64, a) / (@as(f64, a) - @as(f64, b));
        if (before_at) |from| {
            const c = 1200.0 * std.math.log2(FS / (at - from) / hz);
            got.low = @min(got.low, c);
            got.high = @max(got.high, c);
            // Through the middle from well below it: once a turn.
            if (before_cents < 0.0 and c >= 0.0) {
                if (first_up == null) first_up = at else ups += 1.0;
                last_up = at;
            }
            before_cents = c;
        }
        before_at = at;
    }
    if (first_up) |f| if (ups > 0.0) {
        got.rate = ups * FS / (last_up - f);
    };
    return got;
}

/// The pitch from one period of a sine to the next, in cents from `hz`: its
/// largest step, and the farthest it gets.
fn steps_of(x: []const f32, hz: f64) struct { steepest: f64, widest: f64 } {
    var before_at: ?f64 = null;
    var before: ?f64 = null;
    var steepest: f64 = 0.0;
    var widest: f64 = 0.0;
    for (x[0 .. x.len - 1], x[1..], 0..) |a, b, i| {
        if (!(a < 0.0 and b >= 0.0)) continue;
        const at = @as(f64, @floatFromInt(i)) + @as(f64, a) / (@as(f64, a) - @as(f64, b));
        if (before_at) |from| {
            const c = 1200.0 * std.math.log2(FS / (at - from) / hz);
            if (before) |last| steepest = @max(steepest, @abs(c - last));
            widest = @max(widest, @abs(c));
            before = c;
        }
        before_at = at;
    }
    return .{ .steepest = steepest, .widest = widest };
}

/// The most a full vibrato on C6 moves from one period to the next when its
/// depth is set at once: the steepest slope of the glide (1/e of the way in
/// a time constant) and that of the swing together.
const VIBRATO_STEP = 100.0 * (@exp(-1.0) / voice_mod.PRESSURE_TAU_S + std.math.tau * voice_mod.VIBRATO_HZ) / 1046.502;

fn express(eng: *Engine, which: i32, note_id: i32, value: f64) void {
    const ev = clap_note_mod.clap_event_note_expression_t{
        .header = .{ .size = @sizeOf(clap_note_mod.clap_event_note_expression_t), .time = 0, .space_id = 0, .type = clap_note_mod.CLAP_EVENT_NOTE_EXPRESSION, .flags = 0 },
        .expression_id = which,
        .note_id = note_id,
        .port_index = 0,
        .channel = 0,
        .key = -1,
        .value = value,
    };
    clap_note_mod.handle_note_expression(&eng.voice_pool, &eng.voice_mod, &ev);
}

test "voice range: a host's vibrato swings its note by a semitone at full depth, and ends" {
    // Within a cent: one hears 3 to 5 at best, and the pitch of a period,
    // its ends placed between two samples, is within 0.02 cents here (what
    // is left when the vibrato has ended). Within 1 % of the rate: a tenth
    // of the 10 % by which one hears one vibrato faster than another.
    for ([_]f64{ 1.0, 0.25 }) |depth| {
        const eng = try sine_engine();
        defer destroy_test_engine(eng);
        eng.key_from_host(true, 84, 100, 7, 0);
        var rec: [512 * BLOCK_SIZE]f32 = undefined;
        render(eng, rec[0..2048]);
        express(eng, clap_note_mod.CLAP_NOTE_EXPRESSION_VIBRATO, 7, depth);
        render(eng, rec[0..2048]);
        render(eng, &rec);
        const on = swing_of(&rec, 1046.502);
        express(eng, clap_note_mod.CLAP_NOTE_EXPRESSION_VIBRATO, 7, 0.0);
        render(eng, rec[0..4096]);
        render(eng, rec[0..8192]);
        const off_again = swing_of(rec[0..8192], 1046.502);
        std.debug.print("\n  vibrato {d:.2}: {d:.2} to {d:.2} cents at {d:.3} Hz; let go {d:.2} to {d:.2}\n", .{ depth, on.low, on.high, on.rate, off_again.low, off_again.high });
        try std.testing.expect(rms_of(&rec) > 0.001);
        try std.testing.expectApproxEqAbs(100.0 * depth, on.high, 1.0);
        try std.testing.expectApproxEqAbs(-100.0 * depth, on.low, 1.0);
        try std.testing.expectApproxEqRel(@as(f64, 5.5), on.rate, 0.01);
        try std.testing.expect(off_again.high < 1.0 and off_again.low > -1.0);
    }
}

test "voice range: a host's vibrato set at once, in the middle of its swing, makes no step in the pitch" {
    // A host sends steps. The depth glides like the pressure (2.5 ms).
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    eng.key_from_host(true, 84, 100, 7, 0);
    var rec: [80 * BLOCK_SIZE]f32 = undefined;
    render(eng, rec[0..2048]);
    // A quarter turn of 5.5 Hz is 2004 samples: the depth goes to 0 at the
    // top of the swing, and back to 1 after 12 ms, the swing still running.
    var at: usize = 0;
    var depth: f64 = 1.0;
    express(eng, clap_note_mod.CLAP_NOTE_EXPRESSION_VIBRATO, 7, depth);
    while (at < rec.len) {
        const n: usize = if (depth > 0.0) 16 * BLOCK_SIZE else 4 * BLOCK_SIZE;
        render(eng, rec[at..][0..n]);
        at += n;
        depth = 1.0 - depth;
        express(eng, clap_note_mod.CLAP_NOTE_EXPRESSION_VIBRATO, 7, depth);
    }
    const got = steps_of(&rec, 1046.502);
    std.debug.print("\n  vibrato switched in its swing: {d:.2} cents at most from period to period, {d:.2} for the glide and the swing; {d:.1} cents at the widest\n", .{ got.steepest, VIBRATO_STEP, got.widest });
    try std.testing.expect(got.widest > 50.0);
    try std.testing.expect(got.steepest < VIBRATO_STEP);
}

test "voice range: a host's vibrato moves the note it names alone" {
    // Two keys an octave and a fifth apart, a vibrato on the lower. A
    // semitone to either side of 220 Hz, 5.5 times a second, is frequency
    // modulation of index 2.31: the line of the pitch keeps 0.05 of its
    // level (the Bessel function J0), at half the depth it would be 0.69.
    // Eight turns long, so that the window tells the line from its
    // neighbours 5.5 Hz away. The upper note stays as it was.
    const AFTER = 64 * BLOCK_SIZE;
    const TURNS = 501 * BLOCK_SIZE;
    var still: [2]f64 = undefined;
    var moved: [2]f64 = undefined;
    for ([_]*[2]f64{ &still, &moved }, [_]f64{ 0.0, 1.0 }) |lines, depth| {
        const eng = try sine_engine();
        defer destroy_test_engine(eng);
        eng.key_from_host(true, 57, 100, 7, 0);
        eng.key_from_host(true, 76, 100, 8, 0);
        express(eng, clap_note_mod.CLAP_NOTE_EXPRESSION_VIBRATO, 7, depth);
        var take: [AFTER + TURNS]f32 = undefined;
        render(eng, &take);
        lines.* = .{ sine_level(take[AFTER..], 220.0), sine_level(take[AFTER..], 659.2551) };
    }
    std.debug.print("\n  vibrato on one of two: its line at {d:.4} of its level, the other's at {d:.4}\n", .{ moved[0] / still[0], moved[1] / still[1] });
    try std.testing.expect(still[0] > 0.001 and still[1] > 0.001);
    try std.testing.expect(moved[0] < 0.1 * still[0]);
    try std.testing.expectApproxEqRel(still[1], moved[1], 0.01);
}

test "voice range: a host's vibrato begins at the pitch and upwards, the second on a note as the first" {
    // Let go a third of a turn on, 2673 samples: the second would go on
    // from there, downwards, were the place in the turn kept.
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    eng.key_from_host(true, 84, 100, 7, 0);
    var rec: [32 * BLOCK_SIZE]f32 = undefined;
    render(eng, &rec);
    for (0..2) |_| {
        express(eng, clap_note_mod.CLAP_NOTE_EXPRESSION_VIBRATO, 7, 1.0);
        // 15 blocks, a quarter turn: up to the top, never under the pitch.
        render(eng, rec[0 .. 15 * BLOCK_SIZE]);
        const first = swing_of(rec[0 .. 15 * BLOCK_SIZE], 1046.502);
        std.debug.print("\n  vibrato begins: {d:.2} to {d:.2} cents in its first quarter\n", .{ first.low, first.high });
        try std.testing.expect(first.low > -1.0 and first.high > 90.0);
        render(eng, rec[0 .. 6 * BLOCK_SIZE]);
        express(eng, clap_note_mod.CLAP_NOTE_EXPRESSION_VIBRATO, 7, 0.0);
        render(eng, &rec);
    }
    // One that comes while the last still dies away, at the top of the
    // swing, where the depth is heard most: it glides on, without a step.
    express(eng, clap_note_mod.CLAP_NOTE_EXPRESSION_VIBRATO, 7, 1.0);
    render(eng, rec[0 .. 15 * BLOCK_SIZE]);
    express(eng, clap_note_mod.CLAP_NOTE_EXPRESSION_VIBRATO, 7, 0.0);
    render(eng, rec[15 * BLOCK_SIZE ..][0..BLOCK_SIZE]);
    express(eng, clap_note_mod.CLAP_NOTE_EXPRESSION_VIBRATO, 7, 1.0);
    render(eng, rec[16 * BLOCK_SIZE ..]);
    const again = steps_of(&rec, 1046.502);
    std.debug.print("\n  vibrato again while the last dies away: {d:.2} cents at most from period to period, {d:.2} for the glide and the swing\n", .{ again.steepest, VIBRATO_STEP });
    try std.testing.expect(again.widest > 90.0);
    try std.testing.expect(again.steepest < VIBRATO_STEP);
}

test "voice range: poly aftertouch through the matrix raises its note alone" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    route(eng, 0, 5.0, 3.0, 1.0); // AT → level: twice at full pressure
    settle(eng);
    note(eng, 0, 57, 100);
    note(eng, 0, 64, 100);
    var rec: [16384]f32 = undefined;
    render(eng, rec[0..4096]);
    const a0 = sine_level(rec[2048..4096], 220.0);
    const b0 = sine_level(rec[2048..4096], 329.6276);
    eng.handle_midi_event(&[_]u8{ 0xA0, 57, 127 });
    render(eng, rec[4096..]);
    const a1 = sine_level(rec[8192..], 220.0);
    const b1 = sine_level(rec[8192..], 329.6276);
    try std.testing.expectApproxEqAbs(db(2.0), db(a1 / a0), 0.1);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), db(b1 / b0), 0.1);
}

test "voice range: a host's pan places its note, its expression sets its level squared" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    eng.key_from_host(true, 57, 100, 7, 0);
    var left: [8192]f32 = undefined;
    var right: [8192]f32 = undefined;
    render_bus(eng, left[0..2048], right[0..2048]);
    const centre_l = sine_level(left[1024..2048], 220.0);
    const centre_r = sine_level(right[1024..2048], 220.0);
    var ev = clap_note_mod.clap_event_note_expression_t{
        .header = .{ .size = @sizeOf(clap_note_mod.clap_event_note_expression_t), .time = 0, .space_id = 0, .type = clap_note_mod.CLAP_EVENT_NOTE_EXPRESSION, .flags = 0 },
        .expression_id = clap_note_mod.CLAP_NOTE_EXPRESSION_PAN,
        .note_id = 7,
        .port_index = 0,
        .channel = 0,
        .key = 57,
        .value = 1.0,
    };
    clap_note_mod.handle_note_expression(&eng.voice_pool, &eng.voice_mod, &ev);
    ev.expression_id = clap_note_mod.CLAP_NOTE_EXPRESSION_EXPRESSION;
    ev.value = 0.5;
    clap_note_mod.handle_note_expression(&eng.voice_pool, &eng.voice_mod, &ev);
    render_bus(eng, left[2048..], right[2048..]);
    // All the way right: nothing left; equal power, so the right takes the power of both.
    try std.testing.expect(db(sine_level(left[4096..], 220.0) / centre_l) < -60.0);
    const power_before = centre_l * centre_l + centre_r * centre_r;
    const right_now = sine_level(right[4096..], 220.0);
    // Expression 0.5: a quarter of the level (-12 dB, as controller 11).
    try std.testing.expectApproxEqAbs(db(0.25), db(right_now / @sqrt(power_before)), 0.2);
}

// ── The findings of the review before the merge (#541) ───────────────

fn long_render(eng: *Engine, samples: usize) void {
    const left = std.testing.allocator.alloc(f32, samples) catch unreachable;
    defer std.testing.allocator.free(left);
    const right = std.testing.allocator.alloc(f32, samples) catch unreachable;
    defer std.testing.allocator.free(right);
    render_bus(eng, left, right);
}

test "voice range (review F1): mono, a return and the last key up in one block: the voice is let go" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    set(eng, .voice_mode, 1.0);
    settle(eng);
    note(eng, 0, 60, 100);
    long_render(eng, 2048);
    note(eng, 0, 64, 100);
    long_render(eng, 2048);
    off(eng, 0, 64);
    off(eng, 0, 60);
    long_render(eng, 8192);
    try std.testing.expectEqual(@as(usize, 0), active_voices(eng));
}

test "voice range (review F2): a note held in poly and let go after the switch to mono ends" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    note(eng, 0, 60, 100);
    long_render(eng, 2048);
    set(eng, .voice_mode, 1.0);
    settle(eng);
    off(eng, 0, 60);
    long_render(eng, 8192);
    try std.testing.expectEqual(@as(usize, 0), active_voices(eng));
}

test "voice range (review F3): the pedal holds the note of each MPE channel, not the key" {
    {
        // A note let go under the pedal, the key struck on another channel and let go: both end with the pedal.
        const eng = try sine_engine();
        defer destroy_test_engine(eng);
        set(eng, .mpe_on, 1.0);
        settle(eng);
        eng.handle_midi_event(&[_]u8{ 0xB0, 64, 127 });
        note(eng, 1, 60, 100);
        off(eng, 1, 60);
        note(eng, 2, 60, 100);
        long_render(eng, 1024);
        eng.handle_midi_event(&[_]u8{ 0xB0, 64, 0 });
        off(eng, 2, 60);
        long_render(eng, 8192);
        try std.testing.expectEqual(@as(usize, 0), active_voices(eng));
    }
    {
        // Two channels hold the key, one lets go under the pedal: the pedal up ends that note alone.
        const eng = try sine_engine();
        defer destroy_test_engine(eng);
        set(eng, .mpe_on, 1.0);
        settle(eng);
        eng.handle_midi_event(&[_]u8{ 0xB0, 64, 127 });
        note(eng, 1, 60, 100);
        note(eng, 2, 60, 100);
        off(eng, 1, 60);
        long_render(eng, 1024);
        eng.handle_midi_event(&[_]u8{ 0xB0, 64, 0 });
        long_render(eng, 8192);
        try std.testing.expectEqual(@as(usize, 1), active_voices(eng));
    }
}

test "voice range (review F4): a note struck before MPE was switched on ends when let go" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    note(eng, 1, 60, 100);
    long_render(eng, 1024);
    set(eng, .mpe_on, 1.0);
    settle(eng);
    off(eng, 1, 60);
    long_render(eng, 8192);
    try std.testing.expectEqual(@as(usize, 0), active_voices(eng));
}

test "voice range: what all notes off or a new MPE zone has let go ends no note struck on that key since" {
    const let_go = [_][]const [3]u8{
        &.{.{ 0xB0, 123, 0 }},
        // The lower zone with 7 members: channel 3 stays one of them.
        &.{ .{ 0xB0, 101, 0 }, .{ 0xB0, 100, 6 }, .{ 0xB0, 6, 7 } },
    };
    for (let_go) |messages| {
        const eng = try sine_engine();
        defer destroy_test_engine(eng);
        set(eng, .mpe_on, 1.0);
        settle(eng);
        note(eng, 2, 60, 100);
        long_render(eng, 1024);
        for (messages) |m| eng.handle_midi_event(&m);
        long_render(eng, 8192);
        try std.testing.expectEqual(@as(usize, 0), active_voices(eng));
        // Another keyboard, on the manager's channel, strikes the key; then the finger leaves the MPE controller.
        note(eng, 0, 60, 100);
        off(eng, 2, 60);
        long_render(eng, 8192);
        try std.testing.expectEqual(@as(usize, 1), active_voices(eng));
        off(eng, 0, 60);
        long_render(eng, 8192);
        try std.testing.expectEqual(@as(usize, 0), active_voices(eng));
    }
}

test "voice range (review F5): a host's tuning that comes with the note is there from its first sample" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    eng.key_from_host(true, 57, 100, 7, 0);
    var ev = clap_note_mod.clap_event_note_expression_t{
        .header = .{ .size = @sizeOf(clap_note_mod.clap_event_note_expression_t), .time = 0, .space_id = 0, .type = clap_note_mod.CLAP_EVENT_NOTE_EXPRESSION, .flags = 0 },
        .expression_id = clap_note_mod.CLAP_NOTE_EXPRESSION_TUNING,
        .note_id = 7,
        .port_index = 0,
        .channel = 0,
        .key = 57,
        .value = 12.0,
    };
    clap_note_mod.handle_note_expression(&eng.voice_pool, &eng.voice_mod, &ev);
    var rec: [1024]f32 = undefined;
    render(eng, &rec);
    try std.testing.expectApproxEqRel(@as(f64, 440.0), sine_freq(&rec), 2e-3);
}

test "voice range (review F6): legato, two keys struck into a voice that rings out start it again" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    set(eng, .voice_mode, 2.0);
    set(eng, .env_release, 2.0);
    settle(eng);
    note(eng, 0, 60, 100);
    var rec: [8192]f32 = undefined;
    render(eng, rec[0..2048]);
    off(eng, 0, 60);
    render(eng, rec[0..4096]);
    const ringing = rms_of(rec[3072..4096]);
    note(eng, 0, 64, 100);
    note(eng, 0, 67, 100);
    render(eng, &rec);
    // Back to its sustain (1) from where the release had taken it (0.82
    // after 80 ms of a release of 2 s): 1.22 times as loud. Without the
    // start again it rings on down: 0.68.
    try std.testing.expect(rms_of(rec[4096..]) > 1.1 * ringing);
}

test "voice range (review F7): MPE legato, the second finger's channel bends the voice" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    set(eng, .mpe_on, 1.0);
    set(eng, .voice_mode, 2.0);
    settle(eng);
    note(eng, 1, 57, 100);
    note(eng, 2, 64, 100);
    const value: u16 = 8192 + @as(u16, @intFromFloat(@round(8191.0 * 2.0 / 48.0)));
    eng.handle_midi_event(&[_]u8{ 0xE2, @intCast(value & 0x7F), @intCast(value >> 7) });
    var rec: [8192]f32 = undefined;
    render(eng, &rec);
    try std.testing.expectApproxEqRel(329.6276 * std.math.pow(f64, 2.0, 2.0 / 12.0), sine_freq(rec[4096..]), 2e-3);
}

test "voice range (review F9): a route of the pitch taken away leaves the note at its pitch" {
    const eng = try sine_engine();
    defer destroy_test_engine(eng);
    route(eng, 0, 4.0, 2.0, 1.0); // Vel → Pitch: +200 cents at 127
    settle(eng);
    note(eng, 0, 57, 127);
    var rec: [8192]f32 = undefined;
    render(eng, &rec);
    try std.testing.expectApproxEqRel(220.0 * std.math.pow(f64, 2.0, 2.0 / 12.0), sine_freq(rec[4096..]), 2e-3);
    // As the matrix of the UI takes a route away: source, target and amount to 0.
    route(eng, 0, 0.0, 0.0, 0.0);
    render(eng, &rec);
    try std.testing.expectApproxEqRel(@as(f64, 220.0), sine_freq(rec[4096..]), 2e-3);
}
