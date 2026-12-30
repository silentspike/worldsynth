//! The engine's tests: the arpeggiator, chord memory and the timing of MIDI notes.
//! Moved out of engine.zig unchanged (2026-11-26): a file for each part of
//! the engine, so that work on different parts does not meet at the end of
//! one file. A new test goes into the file of its part.

const std = @import("std");
const clock_tape = @import("clock_tape.zig");
const midi_clock = @import("../../io/midi_clock.zig");
const voice = @import("../../dsp/voice.zig");

const engine_zig = @import("../engine.zig");
const BLOCK_SIZE = engine_zig.BLOCK_SIZE;
const Engine = engine_zig.Engine;

const test_support = @import("support.zig");
const create_test_engine = test_support.create_test_engine;
const destroy_test_engine = test_support.destroy_test_engine;
const fx_test_engine = test_support.fx_test_engine;
const sine_test_engine = test_support.sine_test_engine;

/// The pitch of what sounds in `samples`, from its zero crossings.
fn pitch_of(samples: []const f32, sample_rate: f32) f32 {
    var crossings: f32 = 0.0;
    var first: ?usize = null;
    var last_at: usize = 0;
    for (samples[0 .. samples.len - 1], samples[1..], 0..) |a, b, i| {
        if (a <= 0.0 and b > 0.0) {
            if (first == null) first = i else crossings += 1.0;
            last_at = i;
        }
    }
    const from = first orelse return 0.0;
    if (crossings < 1.0) return 0.0;
    return crossings * sample_rate / @as(f32, @floatFromInt(last_at - from));
}

test "arpeggiator: the keys held come out as its pattern, on its steps; off, they sound as they are" {
    // The UI sent the seven controls of the arpeggiator and nobody read
    // them; its play button moved a light. A chord held with the
    // arpeggiator on: one note at a time, upwards, an eighth each.
    const eng = try fx_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.master_volume, 0.2);
    eng.param_state.set_param(.arp_on, 1.0);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    eng.process(&out_l, &out_r, BLOCK_SIZE); // the switch is read
    for ([_]u8{ 67, 60, 64 }) |note| eng.handle_midi_event(&[_]u8{ 0x90, note, 100 });

    const rate = eng.sample_rate;
    const step: usize = @intFromFloat(@round(0.25 * rate)); // an eighth at 120 bpm
    const allocator = std.testing.allocator;
    const sound = try allocator.alloc(f32, 9 * step);
    defer allocator.free(sound);
    var filled: usize = 0;
    var most_voices: u32 = 0;
    while (filled + BLOCK_SIZE <= sound.len) : (filled += BLOCK_SIZE) {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        @memcpy(sound[filled .. filled + BLOCK_SIZE], &out_l);
        most_voices = @max(most_voices, eng.voice_manager.active_count());
    }
    const wanted = [_]f32{ 261.63, 329.63, 392.00, 261.63, 329.63, 392.00, 261.63, 329.63 };
    std.debug.print("\n[WP-073] arpeggiator in the engine, C E G held, eighths at 120 bpm:", .{});
    for (wanted, 0..) |hz, i| {
        // The first half of the step: the note sounds for three quarters of it.
        const heard = pitch_of(sound[i * step + step / 8 .. i * step + step / 2], rate);
        std.debug.print(" {d:.1}", .{heard});
        try std.testing.expectApproxEqRel(hz, heard, 0.02);
    }
    std.debug.print(" Hz\n", .{});

    // Keys up: the note that sounds ends, nothing follows.
    for ([_]u8{ 60, 64, 67 }) |note| eng.handle_midi_event(&[_]u8{ 0x80, note, 0 });
    for (0..4 * step / BLOCK_SIZE) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    var after: f32 = 0.0;
    for (0..step / BLOCK_SIZE) |_| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        for (out_l) |value| after = @max(after, @abs(value));
    }
    try std.testing.expect(after < 1e-4);

    // Switched off under held keys: they sound together.
    for ([_]u8{ 60, 64, 67 }) |note| eng.handle_midi_event(&[_]u8{ 0x90, note, 100 });
    for (0..10) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    eng.param_state.set_param(.arp_on, 0.0);
    for (0..10) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(u32, 3), eng.voice_manager.active_count());
    // And their note-offs reach them.
    for ([_]u8{ 60, 64, 67 }) |note| eng.handle_midi_event(&[_]u8{ 0x80, note, 0 });
    for (0..5 * step / BLOCK_SIZE) |_| eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(u32, 0), eng.voice_manager.active_count());
}

test "arpeggiator: mode, octaves, rate and ratchet from the UI reach the pattern" {
    const eng = try fx_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.master_volume, 0.2);
    eng.param_state.set_param(.arp_on, 1.0);
    eng.param_state.set_param(.arp_mode, 1.0 / 3.0); // down
    eng.param_state.set_param(.arp_octaves, 2.0 / 3.0); // two octaves
    eng.param_state.set_param(.arp_rate, 2.0 / 6.0); // quarters
    eng.param_state.set_param(.arp_gate, 0.5);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    for ([_]u8{ 60, 67 }) |note| eng.handle_midi_event(&[_]u8{ 0x90, note, 100 });

    const rate = eng.sample_rate;
    const step: usize = @intFromFloat(@round(0.5 * rate)); // a quarter at 120 bpm
    const allocator = std.testing.allocator;
    const sound = try allocator.alloc(f32, 5 * step);
    defer allocator.free(sound);
    var filled: usize = 0;
    while (filled + BLOCK_SIZE <= sound.len) : (filled += BLOCK_SIZE) {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        @memcpy(sound[filled .. filled + BLOCK_SIZE], &out_l);
    }
    // Down over two octaves of C4 and G4: G5, C5, G4, C4.
    const wanted = [_]f32{ 783.99, 523.25, 392.00, 261.63 };
    for (wanted, 0..) |hz, i| {
        const heard = pitch_of(sound[i * step + step / 16 .. i * step + step / 3], rate);
        try std.testing.expectApproxEqRel(hz, heard, 0.02);
    }
    try std.testing.expectEqual(@as(u8, 1), eng.part_at(0).arp.ratchet_count);
    eng.param_state.set_param(.arp_ratchet, 1.0);
    eng.param_state.set_param(.arp_swing, 0.4);
    eng.param_state.set_param(.arp_probability, 0.25);
    eng.process(&out_l, &out_r, BLOCK_SIZE);
    try std.testing.expectEqual(@as(u8, 4), eng.part_at(0).arp.ratchet_count);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), eng.part_at(0).arp.swing, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), eng.part_at(0).arp.probability, 1e-6);
}

/// The notes of the voices that sound, lowest first.
fn sounding_notes(eng: *Engine, buffer: *[32]u8) []u8 {
    var count: usize = 0;
    for (&eng.voice_pool.hot, &eng.voice_pool.cold) |*hot, *cold| {
        for (0..voice.CHUNK_SIZE) |si| {
            if (!hot.active[si] or count >= buffer.len) continue;
            if (std.mem.indexOfScalar(u8, buffer[0..count], cold.note[si]) != null) continue;
            buffer[count] = cold.note[si];
            count += 1;
        }
    }
    std.mem.sort(u8, buffer[0..count], {}, std.sort.asc(u8));
    return buffer[0..count];
}

test "chord memory: one key sounds its chord; shared notes hold until both keys are up; off, the added notes end" {
    // dsp/chord_memory.zig was never called, and the chord buttons of the
    // UI wrote into the resonator switch of the delay.
    const eng = try sine_test_engine(0);
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.env_release, 0.001);
    eng.param_state.set_param(.chord_on, 1.0);
    eng.param_state.set_param(.chord_interval_1, 4.0);
    eng.param_state.set_param(.chord_interval_2, 7.0);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    var buffer: [32]u8 = undefined;
    const run = struct {
        fn blocks(e: *Engine, l: *[BLOCK_SIZE]f32, r: *[BLOCK_SIZE]f32, count: usize) void {
            for (0..count) |_| e.process(l, r, BLOCK_SIZE);
        }
    };
    run.blocks(eng, &out_l, &out_r, 2);

    // One key: itself, a major third and a fifth.
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    run.blocks(eng, &out_l, &out_r, 4);
    try std.testing.expectEqualSlices(u8, &.{ 60, 64, 67 }, sounding_notes(eng, &buffer));
    // A second key whose chord shares a note with the first.
    eng.handle_midi_event(&[_]u8{ 0x90, 64, 100 });
    run.blocks(eng, &out_l, &out_r, 4);
    try std.testing.expectEqualSlices(u8, &.{ 60, 64, 67, 68, 71 }, sounding_notes(eng, &buffer));
    // The first key up: its notes end, the one the second key asks for too stays.
    eng.handle_midi_event(&[_]u8{ 0x80, 60, 0 });
    run.blocks(eng, &out_l, &out_r, 40);
    try std.testing.expectEqualSlices(u8, &.{ 64, 68, 71 }, sounding_notes(eng, &buffer));
    eng.handle_midi_event(&[_]u8{ 0x80, 64, 0 });
    run.blocks(eng, &out_l, &out_r, 40);
    try std.testing.expectEqualSlices(u8, &.{}, sounding_notes(eng, &buffer));

    // The chord is changed while a key is down: the key lets go of what it started.
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    run.blocks(eng, &out_l, &out_r, 4);
    eng.param_state.set_param(.chord_interval_1, 3.0);
    run.blocks(eng, &out_l, &out_r, 4);
    try std.testing.expectEqualSlices(u8, &.{ 60, 64, 67 }, sounding_notes(eng, &buffer));
    eng.handle_midi_event(&[_]u8{ 0x80, 60, 0 });
    run.blocks(eng, &out_l, &out_r, 40);
    try std.testing.expectEqualSlices(u8, &.{}, sounding_notes(eng, &buffer));

    // Switched off under a key: the notes it added end, the key sounds on.
    eng.handle_midi_event(&[_]u8{ 0x90, 62, 100 });
    run.blocks(eng, &out_l, &out_r, 4);
    try std.testing.expectEqualSlices(u8, &.{ 62, 65, 69 }, sounding_notes(eng, &buffer));
    eng.param_state.set_param(.chord_on, 0.0);
    run.blocks(eng, &out_l, &out_r, 40);
    try std.testing.expectEqualSlices(u8, &.{62}, sounding_notes(eng, &buffer));
    eng.handle_midi_event(&[_]u8{ 0x80, 62, 0 });
    run.blocks(eng, &out_l, &out_r, 40);
    try std.testing.expectEqualSlices(u8, &.{}, sounding_notes(eng, &buffer));

    // All notes off forgets what was asked for: the next key sounds its chord again.
    eng.param_state.set_param(.chord_on, 1.0);
    run.blocks(eng, &out_l, &out_r, 2);
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    run.blocks(eng, &out_l, &out_r, 4);
    eng.handle_midi_event(&[_]u8{ 0xB0, 123, 0 });
    run.blocks(eng, &out_l, &out_r, 40);
    try std.testing.expectEqualSlices(u8, &.{}, sounding_notes(eng, &buffer));
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    run.blocks(eng, &out_l, &out_r, 4);
    try std.testing.expectEqualSlices(u8, &.{ 60, 63, 67 }, sounding_notes(eng, &buffer));

    // With the arpeggiator on, one key is an arpeggio of its chord.
    eng.handle_midi_event(&[_]u8{ 0x80, 60, 0 });
    run.blocks(eng, &out_l, &out_r, 40);
    eng.param_state.set_param(.arp_on, 1.0);
    run.blocks(eng, &out_l, &out_r, 2);
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    var heard = [_]bool{false} ** 128;
    var most_at_once: usize = 0;
    for (0..1200) |_| {
        eng.process(&out_l, &out_r, BLOCK_SIZE);
        const notes = sounding_notes(eng, &buffer);
        most_at_once = @max(most_at_once, notes.len);
        for (notes) |note| heard[note] = true;
    }
    try std.testing.expect(heard[60] and heard[63] and heard[67]);
    try std.testing.expect(most_at_once <= 2); // one at a time; two while one rings out
}

test "midi timing: a note at sample 50 of a block sounds from sample 50, not from the start (#537)" {
    // What the audio callback of the standalone does with a block: the
    // engine renders up to the sample of the message, takes it, renders on.
    // All messages used to go to the start of the block.
    const midi_timing = @import("../../io/midi_timing.zig");
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    eng.param_state.set_param(.osc1_engine, 1.0); // saw
    eng.param_state.set_param(.filter_bypass, 1.0);
    eng.param_state.set_param(.env_attack, 0.0);
    eng.param_state.set_param(.env_sustain, 1.0);
    var out_l: [BLOCK_SIZE]f32 = undefined;
    var out_r: [BLOCK_SIZE]f32 = undefined;
    eng.process(&out_l, &out_r, BLOCK_SIZE); // settle, silent
    const Ctx = struct {
        eng: *Engine,
        l: []f32,
        r: []f32,
        pub fn process(self: *@This(), from: u32, len: u32) void {
            self.eng.process(self.l[from..][0..len], self.r[from..][0..len], len);
        }
        pub fn handle(self: *@This(), bytes: [3]u8) void {
            self.eng.handle_midi_event(&bytes);
        }
    };
    var ctx = Ctx{ .eng = eng, .l = &out_l, .r = &out_r };
    const placed = [_]midi_timing.Placed{.{ .bytes = .{ 0x90, 69, 100 }, .at = 50 }};
    midi_timing.render(&ctx, &placed, BLOCK_SIZE, BLOCK_SIZE);
    var before: f32 = 0.0;
    for (out_l[0..50]) |x| before = @max(before, @abs(x));
    var after: f32 = 0.0;
    for (out_l[50..]) |x| after = @max(after, @abs(x));
    std.debug.print("\n[#537] note at sample 50: peak before {d:.6}, after {d:.4}\n", .{ before, after });
    try std.testing.expect(before == 0.0);
    try std.testing.expect(after > 0.01);
}

/// The arpeggiator on in sixteenths with the gate given, nothing left to chance.
fn set_arp_sixteenths(eng: *Engine, gate: f64) void {
    eng.param_state.set_param(.arp_on, 1.0);
    eng.param_state.set_param(.arp_rate, 5.0 / 6.0); // STEP_BEATS[5]: a quarter beat
    eng.param_state.set_param(.arp_gate, gate);
    eng.param_state.set_param(.arp_probability, 1.0);
    eng.param_state.set_param(.arp_swing, 0.0);
}

/// The frames the layers were given note-ons (or note-offs) on, the first `out.len`.
fn arp_note_frames(eng: *const Engine, on: bool, out: []u64) usize {
    var n: usize = 0;
    for (eng.test_notes.entries[0..eng.test_notes.count]) |e| {
        if (e.on != on or n == out.len) continue;
        out[n] = e.frame;
        n += 1;
    }
    return n;
}

fn expect_frame(expected: f64, got: u64) !void {
    const off = @abs(@as(f64, @floatFromInt(got)) - expected);
    if (off > 1.0) {
        std.debug.print("\n  frame {d}, expected {d:.2}\n", .{ got, expected });
        return error.TestExpectedEqual;
    }
}

test "arpeggiator: every note begins and ends on its own sample, not at the start of its block (#537)" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    set_arp_sixteenths(eng, 0.5);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    eng.process(&l, &r, BLOCK_SIZE); // on before the key comes
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    for (0..140) |_| eng.process(&l, &r, BLOCK_SIZE);
    // 120 bpm at 44.1 kHz: a sixteenth is 5512.5 frames, half of it the
    // gate. Each block began at a multiple of 128: the second note came
    // on 5632, not 5640.
    var ons: [4]u64 = undefined;
    var offs: [3]u64 = undefined;
    try std.testing.expectEqual(ons.len, arp_note_frames(eng, true, &ons));
    try std.testing.expectEqual(offs.len, arp_note_frames(eng, false, &offs));
    for (ons, 0..) |f, k| try expect_frame(128.0 + @floor(5512.5 * @as(f64, @floatFromInt(k))), f);
    for (offs, 0..) |f, k| try expect_frame(128.0 + @floor(5512.5 * @as(f64, @floatFromInt(k)) + 2756.25), f);
    std.debug.print("\n[#537] note-ons on frames {any}, note-offs on {any}\n", .{ ons, offs });
}

test "arpeggiator synced to the host: the steps lie on its grid, and a loop that comes round plays on from where it starts (#537)" {
    const eng = try create_test_engine();
    defer destroy_test_engine(eng);
    set_arp_sixteenths(eng, 0.5);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    const frames_per_beat = 22050.0; // 120 bpm at 44.1 kHz
    // The timeline stands at 10.13 on frame 0; on frame 8960 the loop
    // comes round to 8.0.
    var start: f64 = 10.13;
    for (0..141) |b| {
        const frame: f64 = @floatFromInt(b * BLOCK_SIZE);
        if (b == 70) start = 8.0 - frame / frames_per_beat;
        eng.set_host_position(start + frame / frames_per_beat);
        if (b == 1) eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
        eng.process(&l, &r, BLOCK_SIZE);
    }
    // The key sounds at once (128), the next step on the grid at 10.25
    // (2646), then 10.5 (8158.5); at the jump the note ends and the step
    // on 8.0 plays (8960), the next on 8.25 (14472.5).
    var ons: [5]u64 = undefined;
    var offs: [4]u64 = undefined;
    try std.testing.expectEqual(ons.len, arp_note_frames(eng, true, &ons));
    try std.testing.expectEqual(offs.len, arp_note_frames(eng, false, &offs));
    for (ons, [_]f64{ 128.0, 2646.0, 8158.5, 8960.0, 14472.5 }) |f, want| try expect_frame(want, f);
    // The first note ends where the grid begins; the others after their gate.
    for (offs, [_]f64{ 2646.0, 5402.25, 8960.0, 11716.25 }) |f, want| try expect_frame(want, f);
    std.debug.print("\n[#537] synced: note-ons on frames {any}, note-offs on {any}\n", .{ ons, offs });
}

test "arpeggiator on a MIDI clock: one first step, on the one, wherever between two ticks Start comes, and where the clock begins with it" {
    const FS = 44100.0;
    const Case = struct { share: f64, ran: bool, bpm: f64 = 120.0, frames: u32 = BLOCK_SIZE };
    for ([_]Case{
        .{ .share = 0.02, .ran = true },                               .{ .share = 0.5, .ran = true },
        .{ .share = 0.9, .ran = true },                                .{ .share = 0.98, .ran = true },
        .{ .share = 0.02, .ran = true, .frames = 1024 },               .{ .share = 0.9, .ran = true, .frames = 1024 },
        .{ .share = 0.02, .ran = false },                              .{ .share = 0.98, .ran = false },
        .{ .share = 0.5, .ran = false, .bpm = 90.0 },                  .{ .share = 0.98, .ran = false, .bpm = 174.0 },
        .{ .share = 0.5, .ran = false, .bpm = 174.0, .frames = 1024 }, .{ .share = 0.5, .ran = true, .bpm = 43.0 },
    }) |case| {
        var rig = midi_clock.TestRig{};
        rig.setup();
        const eng = try create_test_engine();
        defer destroy_test_engine(eng);
        set_arp_sixteenths(eng, 0.5);
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        eng.process(&l, &r, BLOCK_SIZE); // on before the key comes
        eng.test_notes.frame = 0;
        eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
        const period: f64 = 60e9 / (24.0 * case.bpm);
        const span: f64 = @as(f64, @floatFromInt(case.frames)) * 1e9 / FS;
        const zero = 1e9 + 48.0 * period;
        const start = zero - period + case.share * period;
        var tick: usize = if (case.ran) 0 else 48;
        var started: ?u64 = null;
        var sound: std.ArrayList(f32) = .{};
        defer sound.deinit(std.testing.allocator);
        var b: usize = 0;
        while (1e9 + @as(f64, @floatFromInt(b)) * span < zero + 26.0 * period) : (b += 1) {
            const to = 1e9 + @as(f64, @floatFromInt(b + 1)) * span;
            while (true) {
                const at = 1e9 + @as(f64, @floatFromInt(tick)) * period;
                if (started == null and start <= @min(to, at)) {
                    rig.device.offer(0xFA, @intFromFloat(start));
                    started = eng.test_notes.frame;
                } else if (at <= to) {
                    rig.device.offer(0xF8, @intFromFloat(at));
                    tick += 1;
                } else break;
            }
            rig.follower.lead(eng, @intFromFloat(to), case.frames);
            for (0..case.frames / BLOCK_SIZE) |_| {
                eng.process(&l, &r, BLOCK_SIZE);
                try sound.appendSlice(std.testing.allocator, &l);
            }
        }
        // The beats the notes began at from Start on: the four sixteenths of
        // the first beat and the next one's first, each once.
        var n: usize = 0;
        for (eng.test_notes.entries[0..eng.test_notes.count]) |e| {
            if (!e.on or e.frame < started.?) continue;
            const beat = (1e9 + @as(f64, @floatFromInt(e.frame)) * 1e9 / FS - zero) / (24.0 * period);
            const want = 0.25 * @as(f64, @floatFromInt(n));
            // The one to the sample; the others nearer to their own tick
            // than to any other (the tempo is known from the second tick).
            const tolerance = if (n == 0) 1.5 * 1e9 / FS / (24.0 * period) else 0.5 / 24.0;
            if (@abs(beat - want) > tolerance or n > 4) {
                std.debug.print("\n  Start {d:.2} between ticks, clock before it {}, {d:.0} bpm, {d} frames: step {d} at beat {d:.5}\n", .{ case.share, case.ran, case.bpm, case.frames, n, beat });
                return error.TestUnexpectedResult;
            }
            // And it is heard: the 23 ms from its first sample.
            var sum: f64 = 0.0;
            const from: usize = @intCast(e.frame);
            for (sound.items[from..@min(from + 1024, sound.items.len)]) |x| sum += @as(f64, x) * x;
            try std.testing.expect(@sqrt(sum / 1024.0) > 0.01);
            n += 1;
        }
        try std.testing.expectEqual(@as(usize, 5), n);
    }
}

/// The arpeggiator plays sixteenths of one key on a tape of a clock: every
/// step once, in order, each nearer to its own sixteenth than to another.
fn expect_each_step_once(eng: *const Engine, tape: *const clock_tape.Tape, steps: usize) !void {
    var n: usize = 0;
    for (eng.test_notes.entries[0..eng.test_notes.count]) |e| {
        if (!e.on) continue;
        const tick = tape.tick_at(clock_tape.Tape.time_of(eng, e.frame));
        if (@abs(tick - 6.0 * @as(f64, @floatFromInt(n))) >= 3.0) {
            std.debug.print("\n  note {d} began at tick {d:.2}, its step is tick {d}\n", .{ n, tick, 6 * n });
            return error.StepTwiceOrLeftOut;
        }
        n += 1;
    }
    try std.testing.expectEqual(steps, n);
}

/// An engine whose arpeggiator plays sixteenths, a key held.
fn arp_on_a_key() !*Engine {
    const eng = try create_test_engine();
    set_arp_sixteenths(eng, 0.5);
    var l: [BLOCK_SIZE]f32 = undefined;
    var r: [BLOCK_SIZE]f32 = undefined;
    eng.process(&l, &r, BLOCK_SIZE); // on before the key comes
    eng.handle_midi_event(&[_]u8{ 0x90, 60, 100 });
    return eng;
}

test "arpeggiator on a MIDI clock that begins with Start: the one plays once and for its whole length, in small blocks and in ones longer than a tick" {
    for ([_]u32{ 128, 512, 1024 }) |frames| for ([_]f64{ 60.0, 90.0, 100.0, 174.0 }) |bpm| for (0..8) |lag| {
        var rig = midi_clock.TestRig{};
        rig.setup();
        const eng = try arp_on_a_key();
        defer destroy_test_engine(eng);
        // Nothing before: 120 bpm is held until the second tick says more.
        var tape = clock_tape.Tape{};
        tape.now += 60e6 + 2.9e6 * @as(f64, @floatFromInt(lag));
        tape.add(clock_tape.START, tape.now - 1e6);
        tape.ticks(27, bpm);
        tape.play(&rig, eng, frames, tape.now);
        errdefer std.debug.print("\n  {d} frames, {d} bpm, lag {d}\n", .{ frames, bpm, lag });
        try expect_each_step_once(eng, &tape, 5);
        // Half a sixteenth long, to within half a tick or a block.
        var began: ?u64 = null;
        const first_len = for (eng.test_notes.entries[0..eng.test_notes.count]) |e| {
            if (e.on) began = began orelse e.frame else if (began) |b| break clock_tape.Tape.time_of(eng, e.frame) - clock_tape.Tape.time_of(eng, b);
        } else return error.NoEnd;
        const tick = 60e9 / (24.0 * bpm);
        const block = @as(f64, @floatFromInt(frames)) * 1e9 / 44100.0;
        try std.testing.expectApproxEqAbs(3.0 * tick, first_len, @max(0.5 * tick, block));
    };
}

test "arpeggiator on a MIDI clock whose tempo jumps: no step twice, none left out, wherever between two steps it jumps" {
    const Jump = struct { from: f64, to: f64 };
    for ([_]u32{ 128, 1024 }) |frames| for ([_]Jump{ .{ .from = 120, .to = 100 }, .{ .from = 120, .to = 80 }, .{ .from = 90, .to = 180 }, .{ .from = 174, .to = 87 } }) |jump| for (0..12) |phase| {
        var rig = midi_clock.TestRig{};
        rig.setup();
        const eng = try arp_on_a_key();
        defer destroy_test_engine(eng);
        var tape = clock_tape.Tape{};
        tape.now += 50e6;
        tape.add(clock_tape.START, tape.now - 1e6);
        tape.ticks(48 + phase, jump.from);
        tape.ticks(48 - phase + 3, jump.to);
        tape.play(&rig, eng, frames, tape.now);
        errdefer std.debug.print("\n  {d} frames, {d} to {d} bpm {d} ticks after the beat\n", .{ frames, jump.from, jump.to, phase });
        try expect_each_step_once(eng, &tape, 17);
    };
}

fn the_key(_: i64) u7 {
    return 60;
}

test "arpeggiator: the song set a quarter of a beat or more away while it plays: each step it comes by once, on its frame, and no note left" {
    for (clock_tape.JUMPS) |off| for (0..12) |phase| {
        const eng = try arp_on_a_key();
        defer destroy_test_engine(eng);
        try clock_tape.expect_steps_across_a_jump(eng, off, phase, the_key);
        var l: [BLOCK_SIZE]f32 = undefined;
        var r: [BLOCK_SIZE]f32 = undefined;
        eng.handle_midi_event(&[_]u8{ 0x80, 60, 0 });
        for (0..100) |_| eng.process(&l, &r, BLOCK_SIZE); // over a step
        try clock_tape.expect_none_left(eng);
    };
}
