//! The engine's tests of the step sequencer (#540): it plays its pattern
//! from the key held, each note on its own sample; its locks are the
//! layer's parameters until the next trig; with the host it follows the
//! song's position; a slide glides from the note before. Each fails on
//! main as it was: there the sequencer was not in the engine.

const std = @import("std");
const clock_tape = @import("clock_tape.zig");
const midi_clock = @import("../../io/midi_clock.zig");
const param = @import("../param.zig");
const sequencer = @import("../../dsp/sequencer.zig");

const engine_zig = @import("../engine.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;

const test_support = @import("support.zig");
const create_test_engine = test_support.create_test_engine;
const destroy_test_engine = test_support.destroy_test_engine;
const render_bus = test_support.render_bus;

/// A sixteenth at 120 bpm and 44.1 kHz.
const STEP_FRAMES: f64 = 44100.0 * 0.5 / 4.0;

fn set(eng: *Engine, id: param.ParamID, value: f64) void {
    eng.param_state.set_param(id, value);
}

fn blocks(eng: *Engine, n: usize) void {
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    for (0..n) |_| render_bus(eng, &l, &r);
}

fn pattern_of(notes: []const ?i8) sequencer.Pattern {
    var p = sequencer.Pattern{};
    p.length = @intCast(notes.len);
    for (notes, 0..) |maybe, i| if (maybe) |n| {
        p.steps[i] = .{ .trig = 1, .note = n, .velocity = 100, .length = 0.5 };
    };
    return p;
}

fn seq_engine(pattern: sequencer.Pattern) !*Engine {
    const eng = try create_test_engine();
    set(eng, .osc1_engine, 0.0);
    set(eng, .env_attack, 0.001);
    set(eng, .env_sustain, 1.0);
    set(eng, .env_release, 0.01);
    set(eng, .seq_on, 1.0);
    _ = eng.set_seq_pattern(0, 0, pattern).?;
    blocks(eng, 1);
    return eng;
}

/// The note-ons the voices got since `from` (an index of the engine's log), with their frames.
fn note_ons(eng: *Engine, from: usize, notes: []u7, frames: []u64) usize {
    var n: usize = 0;
    for (eng.test_notes.entries[from..eng.test_notes.count]) |e| {
        if (!e.on or n >= notes.len) continue;
        notes[n] = e.note;
        frames[n] = e.frame;
        n += 1;
    }
    return n;
}

test "sequencer in the engine: a key held plays the pattern from it, each note on its own sample; let go, it stops" {
    const eng = try seq_engine(pattern_of(&.{ 0, 7, null, 12 }));
    defer destroy_test_engine(eng);
    const start = eng.test_notes.frame;
    const logged = eng.test_notes.count;
    eng.handle_midi_event(&[_]u8{ 0x90, 62, 100 });
    blocks(eng, 200); // 25600 frames: steps 0 to 4
    var notes: [16]u7 = undefined;
    var frames: [16]u64 = undefined;
    const n = note_ons(eng, logged, &notes, &frames);
    try std.testing.expect(n >= 4);
    try std.testing.expectEqualSlices(u7, &.{ 62, 69, 74, 62 }, notes[0..4]);
    // Step 0 at the key, step 1 a sixteenth later, step 3 three, step 4 four.
    const want = [_]f64{ 0.0, STEP_FRAMES, 3.0 * STEP_FRAMES, 4.0 * STEP_FRAMES };
    for (want, frames[0..4]) |w, f| {
        const got: f64 = @floatFromInt(f - start);
        try std.testing.expect(@abs(got - w) <= 1.0);
    }
    eng.handle_midi_event(&[_]u8{ 0x80, 62, 0 });
    blocks(eng, 2);
    const after = eng.test_notes.count;
    blocks(eng, 100);
    try std.testing.expectEqual(@as(usize, 0), note_ons(eng, after, &notes, &frames));
}

test "sequencer in the engine: a lock is the layer's parameter from its trig to the next, then the value comes back" {
    var p = pattern_of(&.{ 0, 0, 0, 0 });
    p.locks[0] = .{ .step = 1, .param = @intFromEnum(param.ParamID.filter_cutoff), .value = 444.0 };
    p.lock_count = 1;
    const eng = try seq_engine(p);
    defer destroy_test_engine(eng);
    set(eng, .filter_cutoff, 9000.0);
    blocks(eng, 1);
    const cutoff = @intFromEnum(param.ParamID.filter_cutoff);
    const values = &(&eng.parts[0]).params_local.values;
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    blocks(eng, 1);
    try std.testing.expectEqual(@as(f64, 9000.0), values[cutoff]);
    // Step 1 begins at 5512.5 frames (block 43); step 2 at 11025 (block 86).
    blocks(eng, 50);
    try std.testing.expectEqual(@as(f64, 444.0), values[cutoff]);
    // A new version of the parameters meanwhile: the lock stays in it.
    set(eng, .filter_resonance, 0.3);
    blocks(eng, 1);
    try std.testing.expectEqual(@as(f64, 444.0), values[cutoff]);
    blocks(eng, 40);
    try std.testing.expectEqual(@as(f64, 9000.0), values[cutoff]);
}

test "sequencer in the engine: always, with the host, the pattern stands where the song's position says" {
    const eng = try seq_engine(pattern_of(&.{ 0, 1, 2, 3 }));
    defer destroy_test_engine(eng);
    set(eng, .seq_play, 1.0);
    eng.set_host_tempo(120.0);
    const logged = eng.test_notes.count;
    // The host at beat 5.25: step 21 of the song, step 1 of the pattern.
    var beat: f64 = 5.25;
    for (0..30) |_| {
        eng.set_host_position(beat);
        blocks(eng, 1);
        beat += @as(f64, BLOCK_SIZE) / 22050.0;
    }
    var notes: [16]u7 = undefined;
    var frames: [16]u64 = undefined;
    const n = note_ons(eng, logged, &notes, &frames);
    try std.testing.expect(n >= 1);
    try std.testing.expectEqual(@as(u7, 61), notes[0]);
    eng.set_host_position(null);
}

test "sequencer in the engine: a slide glides from the note before in the slide's time" {
    var p = pattern_of(&.{ 0, 12 });
    p.steps[0].length = 2.0;
    p.steps[1].slide = 1;
    const eng = try seq_engine(p);
    defer destroy_test_engine(eng);
    set(eng, .seq_slide_time, 0.2);
    blocks(eng, 1);
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    blocks(eng, 45); // past step 1 (5512.5 frames)
    const ps = &eng.voice_mod.parts[0];
    const v = ps.last_voice.?;
    const st = &eng.voice_mod.voices[v];
    try std.testing.expectApproxEqAbs(@as(f32, 72.0), st.note, 1e-6);
    try std.testing.expect(st.gliding);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), st.glide_from, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2 * 44100.0), st.glide_len, 1.0);
}

test "sequencer in the engine: a chain goes on to its next pattern (review R6)" {
    var p0 = pattern_of(&.{0});
    p0.next = 2; // then pattern 1
    const eng = try seq_engine(p0);
    defer destroy_test_engine(eng);
    _ = eng.set_seq_pattern(0, 1, pattern_of(&.{1})).?;
    blocks(eng, 1);
    const logged = eng.test_notes.count;
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    blocks(eng, 200);
    var notes: [16]u7 = undefined;
    var frames: [16]u64 = undefined;
    const n = note_ons(eng, logged, &notes, &frames);
    try std.testing.expect(n >= 4);
    try std.testing.expectEqualSlices(u7, &.{ 60, 61, 61, 61 }, notes[0..4]);
}

test "sequencer in the engine: a lock outlives automation of the layer, and the automated value is the one that comes back (review R7)" {
    var p = pattern_of(&.{ 0, 0, 0, 0 });
    p.locks[0] = .{ .step = 1, .param = @intFromEnum(param.ParamID.filter_cutoff), .value = 444.0 };
    p.lock_count = 1;
    const eng = try seq_engine(p);
    defer destroy_test_engine(eng);
    set(eng, .filter_cutoff, 9000.0);
    blocks(eng, 1);
    const cutoff = @intFromEnum(param.ParamID.filter_cutoff);
    const values = &(&eng.parts[0]).params_local.values;
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    blocks(eng, 50);
    try std.testing.expectEqual(@as(f64, 444.0), values[cutoff]);
    // The host automates the resonance, and the locked cutoff itself.
    eng.set_param_rt_of(eng.part_at(0), @intFromEnum(param.ParamID.filter_resonance), 0.4);
    eng.set_param_rt_of(eng.part_at(0), cutoff, 7000.0);
    eng.publish_params();
    blocks(eng, 1);
    try std.testing.expectEqual(@as(f64, 444.0), values[cutoff]);
    blocks(eng, 40);
    try std.testing.expectEqual(@as(f64, 7000.0), values[cutoff]);
}

test "sequencer in the engine: switched off, its notes end before the key held sounds on its own (review R8)" {
    var p = pattern_of(&.{0});
    p.steps[0].length = 8.0;
    const eng = try seq_engine(p);
    defer destroy_test_engine(eng);
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    blocks(eng, 20);
    const logged = eng.test_notes.count;
    set(eng, .seq_on, 0.0);
    blocks(eng, 2);
    const log = eng.test_notes.entries[logged..eng.test_notes.count];
    try std.testing.expect(log.len >= 2);
    const last = log[log.len - 1];
    try std.testing.expect(last.on and last.note == 60);
    try std.testing.expect(!log[log.len - 2].on and log[log.len - 2].note == 60);
}

test "sequencer in the engine: all notes off lets go of the keys the sequencer holds (review R9)" {
    const eng = try seq_engine(pattern_of(&.{ 0, 0 }));
    defer destroy_test_engine(eng);
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    blocks(eng, 20);
    eng.handle_midi_event(&[_]u8{ 0xB0, 123, 0 });
    blocks(eng, 2);
    const logged = eng.test_notes.count;
    blocks(eng, 200);
    var notes: [16]u7 = undefined;
    var frames: [16]u64 = undefined;
    try std.testing.expectEqual(@as(usize, 0), note_ons(eng, logged, &notes, &frames));
}

test "sequencer in the engine: in legato a slide glides in the slide's time, without a glide of the layer (review R10)" {
    var p = pattern_of(&.{ 0, 12 });
    p.steps[0].length = 2.0;
    p.steps[1].slide = 1;
    const eng = try seq_engine(p);
    defer destroy_test_engine(eng);
    set(eng, .voice_mode, 2.0);
    set(eng, .seq_slide_time, 0.2);
    blocks(eng, 1);
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    blocks(eng, 45);
    const ps = &eng.voice_mod.parts[0];
    const st = &eng.voice_mod.voices[ps.last_voice.?];
    try std.testing.expectApproxEqAbs(@as(f32, 72.0), st.note, 1e-6);
    try std.testing.expect(st.gliding);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2 * 44100.0), st.glide_len, 1.0);
}

test "sequencer in the engine: a locked cutoff stands at its value within 3 ms of the trig and at its own again 3 ms after the step (8-SeqLock)" {
    // 4.7 octaves down: through the cutoff's own smoother (48 ms) the step of
    // 125 ms reached 650 cents of it, and the step after was 395 cents dark.
    var p = pattern_of(&.{ 0, 0, 0, 0 });
    p.locks[0] = .{ .step = 1, .param = @intFromEnum(param.ParamID.filter_cutoff), .value = 300.0 };
    p.lock_count = 1;
    const eng = try seq_engine(p);
    defer destroy_test_engine(eng);
    set(eng, .filter_cutoff, 8000.0);
    blocks(eng, 4);
    const part = &eng.parts[0];
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    // Step 1 begins at 5512.5 frames, in block 43; 3 ms on is block 45.
    blocks(eng, 46);
    try std.testing.expectApproxEqAbs(std.math.log2(@as(f32, 300.0)), part.cutoff_smoother.current, 0.01);
    // Step 2 at 11025 frames (block 86): the cutoff is back 3 ms on.
    blocks(eng, 43);
    try std.testing.expectApproxEqAbs(std.math.log2(@as(f32, 8000.0)), part.cutoff_smoother.current, 0.01);
    // And the smoother is at its own pace again (48 ms).
    try std.testing.expect(part.cutoff_smoother.coeff < 0.001);
}

test "sequencer in the engine: a MIDI clock that is stopped and sends no more: it waits for the next Start, or to be switched on anew" {
    const eng = try seq_engine(pattern_of(&.{ 0, 1, 2, 3 }));
    defer destroy_test_engine(eng);
    set(eng, .seq_play, 1.0);
    blocks(eng, 1);
    var rig = midi_clock.TestRig{};
    rig.setup();
    var tape = clock_tape.Tape{};
    tape.now += 50e6;
    tape.add(clock_tape.START, tape.now - 1e6);
    tape.ticks(24, 120.0);
    const stop = tape.now - 5e6;
    tape.add(clock_tape.STOP, stop);
    tape.play(&rig, eng, 128, stop + 1e9);
    var after: usize = 0;
    var during: usize = 0;
    for (eng.test_notes.entries[0..eng.test_notes.count]) |e| {
        if (!e.on) continue;
        if (clock_tape.Tape.time_of(eng, e.frame) > stop) after += 1 else during += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), during);
    try std.testing.expectEqual(@as(usize, 0), after);
    // Switched off and on by hand, it plays without the clock.
    set(eng, .seq_on, 0.0);
    blocks(eng, 2);
    set(eng, .seq_on, 1.0);
    const logged = eng.test_notes.count;
    blocks(eng, 200);
    var notes: [16]u7 = undefined;
    var frames: [16]u64 = undefined;
    try std.testing.expect(note_ons(eng, logged, &notes, &frames) >= 4);
}

test "sequencer in the engine: a MIDI clock whose tempo jumps: every step of the pattern once, in order" {
    for ([_]f64{ 80.0, 100.0, 180.0 }) |to| for (0..6) |phase| {
        const eng = try seq_engine(pattern_of(&.{ 0, 1, 2, 3 }));
        defer destroy_test_engine(eng);
        set(eng, .seq_play, 1.0);
        blocks(eng, 1);
        var rig = midi_clock.TestRig{};
        rig.setup();
        var tape = clock_tape.Tape{};
        tape.now += 50e6;
        tape.add(clock_tape.START, tape.now - 1e6);
        tape.ticks(24 + phase, 120.0);
        tape.ticks(27 - phase, to);
        tape.play(&rig, eng, 128, tape.now);
        var n: u7 = 0;
        for (eng.test_notes.entries[0..eng.test_notes.count]) |e| {
            if (!e.on) continue;
            errdefer std.debug.print("\n  to {d} bpm, {d} ticks after the beat: note {d} is {d}\n", .{ to, phase, n, e.note });
            try std.testing.expectEqual(60 + (n & 3), e.note);
            n += 1;
        }
        try std.testing.expectEqual(@as(u7, 9), n);
    };
}

fn note_of_four(step: i64) u7 {
    return @intCast(60 + @mod(step, 4));
}

test "sequencer in the engine: the song set a quarter of a beat or more away while it plays: each step it comes by once, the one of that place, and no note left" {
    for (clock_tape.JUMPS) |off| for (0..12) |phase| {
        const eng = try seq_engine(pattern_of(&.{ 0, 1, 2, 3 }));
        defer destroy_test_engine(eng);
        set(eng, .seq_play, 1.0);
        blocks(eng, 1);
        try clock_tape.expect_steps_across_a_jump(eng, off, phase, note_of_four);
        set(eng, .seq_on, 0.0);
        blocks(eng, 100);
        try clock_tape.expect_none_left(eng);
    };
}
