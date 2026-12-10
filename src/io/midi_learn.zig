const std = @import("std");
const queue_mod = @import("../platform/midi_inbox.zig");

// ── MIDI-Learn + Launchkey InControl (WP-132) ────────────────────────
// CC→Parameter mapping with learn mode and Novation Launchkey 61 support.
// Engine-side mapping: CC arrives → lookup mapping → set param directly.
// No heap allocation, no blocking.
//
// The audio thread owns the mappings (#537). The WebSocket wrote them while
// the audio thread read them, and the audio thread wrote them while it
// learned: a mapping could be read half old and half new. Other threads
// `post` a command, the audio thread applies it (`apply_commands`) and
// publishes what it has for them to read (`mappings`).
//
// Usage:
//   var ml = MidiLearn{};
//   ml.start_learn(42, 0.0, 1.0);  // learn mode for param 42, range 0-1
//   _ = ml.process_cc(1, 100);      // CC1 → assigned to param 42, returns {42, 0.787}
//   _ = ml.process_cc(1, 64);       // CC1 → dispatches to param 42, returns {42, 0.504}
//   _ = ml.process_cc(2, 64);       // CC2 → unmapped, returns null

pub const ParamId = u32;

const cc_normalized_lut: [128]f32 = blk: {
    var lut: [128]f32 = undefined;
    for (0..lut.len) |i| {
        lut[i] = @as(f32, @floatFromInt(i)) / 127.0;
    }
    break :blk lut;
};

/// The master volume (engine ParamID.master_volume). Its controller goes
/// the way of a fader, see `CcMapping.value`.
pub const VOLUME_PARAM: ParamId = 5;
/// Where unity stands on the way of a volume fader (as on the slider of the UI).
pub const FADER_UNITY_AT: f32 = 0.75;

/// Per-CC mapping entry: which param and what range CC 0-127 maps to.
pub const CcMapping = struct {
    param_id: ParamId,
    min: f32, // param value when CC = 0
    max: f32, // param value when CC = 127

    /// The value of the parameter for a controller at `norm` (0 to 1).
    ///
    /// A straight line from min to max, except for the master volume when
    /// its range goes above unity: that is a gain from nothing to four
    /// (12 dB above unity), and on a straight line unity would stand at a
    /// quarter of the way and everything quieter in the first quarter.
    /// It goes the way of a fader instead: nothing at the bottom, unity at
    /// three quarters, max at the top.
    pub fn value(self: CcMapping, norm: f32) f32 {
        if (self.param_id == VOLUME_PARAM and self.min == 0.0 and self.max > 1.0) {
            const bend = @log(1.0 / self.max) / @log(FADER_UNITY_AT);
            return self.max * std.math.pow(f32, norm, bend);
        }
        return self.min + norm * (self.max - self.min);
    }
};

/// Result of processing a CC: param ID + actual mapped value (not just normalized).
pub const CcEvent = struct {
    param_id: ParamId,
    value: f32, // mapped to param range (min + normalized * (max - min))
};

/// What another thread asks of the mappings.
pub const Command = union(enum) {
    start: struct { param_id: ParamId, min: f32, max: f32 },
    cancel,
    map: struct { cc: u7, mapping: CcMapping },
    /// Remove the mapping of one controller (#540).
    unmap: u7,
    clear,
};

pub const MidiLearn = struct {
    // The audio thread's own.
    cc_map: [128]?CcMapping = [_]?CcMapping{null} ** 128,
    learn_mode: bool = false,
    target_param: ?ParamId = null,
    target_min: f32 = 0.0,
    target_max: f32 = 1.0,
    /// Commands from other threads, for the audio thread.
    commands: queue_mod.BoundedQueue(Command, 64) = .{},
    /// The mappings as the audio thread last had them, for other threads;
    /// odd count while they are written.
    shown: [128]?CcMapping = [_]?CcMapping{null} ** 128,
    shown_seq: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// The parameter being learned, plus one (0: none), for other threads.
    learning_shown: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// How often each controller was applied to its parameter (learned or
    /// mapped), counted by the audio thread: another thread sees which
    /// parameters a controller moved and tells the UI (#540). Wraps.
    applied: [128]std.atomic.Value(u32) = [_]std.atomic.Value(u32){std.atomic.Value(u32).init(0)} ** 128,

    /// Make a MidiLearn that lies in zero pages what `.{}` is, writing only
    /// what is not zero: the upper end of the range and the sequence numbers
    /// of the queue (null, false and 0 are zero bytes already). `.{}` wrote
    /// all three tables, and a new engine touched pages it never needs (WP-090).
    pub fn init_on_zero(self: *MidiLearn) void {
        self.target_max = 1.0;
        for (&self.commands.slots, 0..) |*slot, i| slot.sequence.store(@intCast(i), .monotonic);
    }

    /// Any thread: hand a command to the audio thread. False when too many wait.
    pub fn post(self: *MidiLearn, command: Command) bool {
        return self.commands.push(command);
    }

    /// The audio thread, once a block: apply what other threads asked for.
    pub fn apply_commands(self: *MidiLearn) void {
        var changed = false;
        while (self.commands.pop()) |command| {
            switch (command) {
                .start => |s| self.start_learn(s.param_id, s.min, s.max),
                .cancel => self.cancel_learn(),
                .map => |m| {
                    self.cc_map[m.cc] = m.mapping;
                    changed = true;
                },
                .unmap => |cc| {
                    self.cc_map[cc] = null;
                    changed = true;
                },
                .clear => {
                    self.clear_all();
                    changed = true;
                },
            }
        }
        if (changed) self.publish();
    }

    fn publish(self: *MidiLearn) void {
        _ = self.shown_seq.fetchAdd(1, .acq_rel);
        self.shown = self.cc_map;
        _ = self.shown_seq.fetchAdd(1, .release);
    }

    /// Any thread: the mappings as the audio thread has them. False when
    /// they changed while being read (read again).
    pub fn mappings(self: *MidiLearn, out: *[128]?CcMapping) bool {
        const before = self.shown_seq.load(.acquire);
        if (before % 2 == 1) return false;
        out.* = self.shown;
        // A read that writes: the copy cannot move past it.
        return self.shown_seq.fetchAdd(0, .acq_rel) == before;
    }

    /// Enter learn mode: next CC message will be assigned to param_id with given range.
    pub fn start_learn(self: *MidiLearn, param_id: ParamId, min: f32, max: f32) void {
        self.learn_mode = true;
        self.target_param = param_id;
        self.target_min = min;
        self.target_max = max;
        self.learning_shown.store(param_id +% 1, .release);
    }

    /// Cancel learn mode without assigning.
    pub fn cancel_learn(self: *MidiLearn) void {
        self.learn_mode = false;
        self.target_param = null;
        self.learning_shown.store(0, .release);
    }

    /// The parameter being learned, for another thread; null when none.
    pub fn learning(self: *const MidiLearn) ?ParamId {
        const shown = self.learning_shown.load(.acquire);
        return if (shown == 0) null else shown - 1;
    }

    /// The audio thread: controller `cc` was applied (one writer).
    fn count_applied(self: *MidiLearn, cc: u7) void {
        self.applied[cc].store(self.applied[cc].raw +% 1, .release);
    }

    /// Process incoming CC message.
    /// In learn mode: assigns CC to target parameter, exits learn mode.
    /// Otherwise: dispatches CC value to mapped parameter.
    /// Returns null if CC is unmapped (and not in learn mode).
    pub fn process_cc(self: *MidiLearn, cc: u7, value: u7) ?CcEvent {
        const norm = normalize_cc(value);

        if (!self.learn_mode) {
            const mapping = self.cc_map[cc] orelse return null;
            self.count_applied(cc);
            return .{
                .param_id = mapping.param_id,
                .value = mapping.value(norm),
            };
        }

        if (self.target_param) |pid| {
            const mapping = CcMapping{
                .param_id = pid,
                .min = self.target_min,
                .max = self.target_max,
            };
            self.cc_map[cc] = mapping;
            self.learn_mode = false;
            self.target_param = null;
            self.learning_shown.store(0, .release);
            self.publish();
            self.count_applied(cc);
            return .{
                .param_id = pid,
                .value = mapping.value(norm),
            };
        }

        return null;
    }

    /// Set a mapping directly (from WS command or preset load).
    pub fn map_cc(self: *MidiLearn, cc: u7, param_id: ParamId, min: f32, max: f32) void {
        self.cc_map[cc] = .{ .param_id = param_id, .min = min, .max = max };
        self.publish();
    }

    /// Remove mapping for a CC number.
    pub fn unmap(self: *MidiLearn, cc: u7) void {
        self.cc_map[cc] = null;
        self.publish();
    }

    /// Remove all mappings.
    pub fn clear_all(self: *MidiLearn) void {
        self.cc_map = [_]?CcMapping{null} ** 128;
        self.learn_mode = false;
        self.target_param = null;
        self.learning_shown.store(0, .release);
    }

    /// Count active mappings.
    pub fn mapped_count(self: *const MidiLearn) u8 {
        var count: u8 = 0;
        for (self.cc_map) |entry| {
            if (entry != null) count += 1;
        }
        return count;
    }
};

/// Normalize CC value (0–127) to float (0.0–1.0).
pub fn normalize_cc(value: u7) f32 {
    return cc_normalized_lut[value];
}

// ── Launchkey InControl Protocol ─────────────────────────────────────
// Novation Launchkey 61 uses SysEx messages for InControl mode.
// InControl gives the DAW direct control over knobs, faders, pads, and LEDs.

pub const Launchkey = struct {
    /// SysEx to enable InControl mode on Launchkey 61 MK2.
    /// F0 00 20 29 02 0F 40 F7
    pub const incontrol_on: [8]u8 = .{ 0xF0, 0x00, 0x20, 0x29, 0x02, 0x0F, 0x40, 0xF7 };

    /// SysEx to disable InControl mode (return to standard MIDI).
    /// F0 00 20 29 02 0F 00 F7
    pub const incontrol_off: [8]u8 = .{ 0xF0, 0x00, 0x20, 0x29, 0x02, 0x0F, 0x00, 0xF7 };

    /// Launchkey 61 MK2 default knob CC numbers (InControl mode).
    /// 8 rotary encoders on top row.
    pub const knob_ccs: [8]u7 = .{ 21, 22, 23, 24, 25, 26, 27, 28 };

    /// Build LED feedback message for a knob (CC on channel 16).
    /// Launchkey uses Note On on channel 16 for LED color control.
    /// Returns 3-byte MIDI message: [status, note, velocity].
    pub fn led_feedback(knob_idx: u3, value: u7) [3]u8 {
        // Channel 16 Note On (0x9F), knob note numbers start at 0x15
        return .{ 0x9F, @as(u8, knob_idx) + 0x15, value };
    }

    /// Auto-map 8 Launchkey knobs to consecutive parameter IDs (range 0.0-1.0).
    pub fn auto_map_knobs(ml: *MidiLearn, start_param_id: ParamId) void {
        for (knob_ccs, 0..) |cc, i| {
            ml.cc_map[cc] = .{
                .param_id = start_param_id + @as(u32, @intCast(i)),
                .min = 0.0,
                .max = 1.0,
            };
        }
    }
};

// ── Tests ─────────────────────────────────────────────────────────────

test "midi learn: mappings set from another thread reach the audio thread whole, and are read whole (#537)" {
    const ml = try std.testing.allocator.create(MidiLearn);
    defer std.testing.allocator.destroy(ml);
    ml.* = .{};
    var done = std.atomic.Value(bool).init(false);
    // The WebSocket: mappings whose range says which parameter they are for.
    const writer = try std.Thread.spawn(.{}, struct {
        fn run(m: *MidiLearn, stop: *std.atomic.Value(bool)) void {
            var i: u32 = 0;
            while (i < 20_000) : (i += 1) {
                const id: ParamId = i % 500 + 1;
                const f: f32 = @floatFromInt(id);
                while (!m.post(.{ .map = .{ .cc = @intCast(i % 128), .mapping = .{ .param_id = id, .min = f, .max = 2.0 * f } } })) std.atomic.spinLoopHint();
            }
            stop.store(true, .release);
        }
    }.run, .{ ml, &done });
    // A reader of what is shown (midi_map_get).
    var torn_shown = std.atomic.Value(u32).init(0);
    const reader = try std.Thread.spawn(.{}, struct {
        fn run(m: *MidiLearn, stop: *std.atomic.Value(bool), torn: *std.atomic.Value(u32)) void {
            var copy: [128]?CcMapping = undefined;
            while (!stop.load(.acquire)) {
                if (!m.mappings(&copy)) continue;
                for (copy) |entry| {
                    const e = entry orelse continue;
                    if (e.min != @as(f32, @floatFromInt(e.param_id)) or e.max != 2.0 * e.min) _ = torn.fetchAdd(1, .monotonic);
                }
            }
        }
    }.run, .{ ml, &done, &torn_shown });
    // The audio thread: applies the commands and plays the controllers.
    var torn_played: u32 = 0;
    var cc: u7 = 0;
    while (!done.load(.acquire)) {
        ml.apply_commands();
        if (ml.process_cc(cc, 127)) |event| {
            if (event.value != 2.0 * @as(f32, @floatFromInt(event.param_id))) torn_played += 1;
        }
        cc +%= 1;
    }
    writer.join();
    reader.join();
    ml.apply_commands();
    try std.testing.expectEqual(@as(u32, 0), torn_played);
    try std.testing.expectEqual(@as(u32, 0), torn_shown.load(.monotonic));
    // The last mapping of each controller is what the audio thread has.
    var shown: [128]?CcMapping = undefined;
    try std.testing.expect(ml.mappings(&shown));
    try std.testing.expectEqual(@as(ParamId, (19_999 % 500) + 1), shown[19_999 % 128].?.param_id);
}

test "AC-1: learn mode assigns CC1 to filter cutoff (param 42)" {
    var ml = MidiLearn{};

    // Enter learn mode for param 42 (filter cutoff), range 0-1
    ml.start_learn(42, 0.0, 1.0);
    try std.testing.expect(ml.learn_mode);
    try std.testing.expectEqual(@as(?ParamId, 42), ml.target_param);

    // Send CC1 → should assign CC1 to param 42
    const result = ml.process_cc(1, 100);
    try std.testing.expect(result != null);
    try std.testing.expectEqual(@as(ParamId, 42), result.?.param_id);

    // Learn mode should be off now
    try std.testing.expect(!ml.learn_mode);
    try std.testing.expectEqual(@as(?ParamId, null), ml.target_param);

    // CC1 should be mapped to param 42
    try std.testing.expect(ml.cc_map[1] != null);
    try std.testing.expectEqual(@as(ParamId, 42), ml.cc_map[1].?.param_id);
}

test "AC-2: after learn, CC1 changes filter cutoff" {
    var ml = MidiLearn{};

    // Assign CC1 to param 42, range 0-1
    ml.start_learn(42, 0.0, 1.0);
    _ = ml.process_cc(1, 0);

    // Now send CC1 with value 100 → should dispatch to param 42
    const result = ml.process_cc(1, 100);
    try std.testing.expect(result != null);
    try std.testing.expectEqual(@as(ParamId, 42), result.?.param_id);
    try std.testing.expectApproxEqAbs(@as(f32, 0.787), result.?.value, 0.01);

    // Send CC1 with value 64 → midpoint
    const mid = ml.process_cc(1, 64);
    try std.testing.expect(mid != null);
    try std.testing.expectApproxEqAbs(@as(f32, 0.504), mid.?.value, 0.01);
}

test "CC mapping with custom range" {
    var ml = MidiLearn{};

    // Map CC1 to param 42 with range 20-20000 (like filter cutoff Hz)
    ml.start_learn(42, 20.0, 20000.0);
    _ = ml.process_cc(1, 0);

    // CC 0 → min (20 Hz)
    const r0 = ml.process_cc(1, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), r0.?.value, 0.1);

    // CC 127 → max (20000 Hz)
    const r127 = ml.process_cc(1, 127);
    try std.testing.expectApproxEqAbs(@as(f32, 20000.0), r127.?.value, 1.0);

    // CC 64 → midpoint (~10010 Hz)
    const r64 = ml.process_cc(1, 64);
    try std.testing.expect(r64.?.value > 9900.0 and r64.?.value < 10200.0);
}

test "a controller on the master volume goes the way of a fader: unity at three quarters, 12 dB above it at the top" {
    var ml = MidiLearn{};
    ml.map_cc(7, VOLUME_PARAM, 0.0, 4.0);
    try std.testing.expectEqual(@as(f32, 0.0), ml.process_cc(7, 0).?.value);
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), ml.process_cc(7, 127).?.value, 1e-5);
    // Three quarters of the way (CC 95 is 0.748): unity, within a fifth of a dB.
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), ml.process_cc(7, 95).?.value, 0.02);
    // Half way: 17 dB down, not 6 dB up.
    try std.testing.expectApproxEqAbs(@as(f32, 0.1417), ml.process_cc(7, 64).?.value, 0.01);
    // It rises all the way.
    var before: f32 = -1.0;
    for (0..128) |cc| {
        const now = ml.process_cc(7, @intCast(cc)).?.value;
        try std.testing.expect(now > before);
        before = now;
    }
    // A mapping made before the volume went above unity (0 to 1), and every other parameter: a straight line.
    ml.map_cc(8, VOLUME_PARAM, 0.0, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.504), ml.process_cc(8, 64).?.value, 0.001);
    ml.map_cc(9, 31, 0.0, 4.0);
    try std.testing.expectApproxEqAbs(@as(f32, 2.016), ml.process_cc(9, 64).?.value, 0.001);
}

test "AC-3: CC value 0-127 correctly normalized to 0.0-1.0" {
    try std.testing.expectEqual(@as(f32, 0.0), normalize_cc(0));
    try std.testing.expectEqual(@as(f32, 1.0), normalize_cc(127));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), normalize_cc(64), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), normalize_cc(32), 0.01);

    // Verify full range is monotonic
    var prev: f32 = -1.0;
    for (0..128) |i| {
        const val = normalize_cc(@intCast(i));
        try std.testing.expect(val > prev);
        try std.testing.expect(val >= 0.0 and val <= 1.0);
        prev = val;
    }
}

test "AC-4: multiple CCs mapped simultaneously" {
    var ml = MidiLearn{};

    // Map CC1 → param 10 (cutoff), range 0-1
    ml.start_learn(10, 0.0, 1.0);
    _ = ml.process_cc(1, 0);

    // Map CC7 → param 20 (volume), range 0-1
    ml.start_learn(20, 0.0, 1.0);
    _ = ml.process_cc(7, 0);

    // Map CC74 → param 30 (resonance), range 0-1
    ml.start_learn(30, 0.0, 1.0);
    _ = ml.process_cc(74, 0);

    try std.testing.expectEqual(@as(u8, 3), ml.mapped_count());

    // All three dispatch correctly
    const r1 = ml.process_cc(1, 127);
    try std.testing.expectEqual(@as(ParamId, 10), r1.?.param_id);
    try std.testing.expectEqual(@as(f32, 1.0), r1.?.value);

    const r7 = ml.process_cc(7, 64);
    try std.testing.expectEqual(@as(ParamId, 20), r7.?.param_id);

    const r74 = ml.process_cc(74, 0);
    try std.testing.expectEqual(@as(ParamId, 30), r74.?.param_id);
    try std.testing.expectEqual(@as(f32, 0.0), r74.?.value);
}

test "AC-N1: unmapped CC returns null, no crash" {
    var ml = MidiLearn{};

    // No mappings — all CCs return null
    for (0..128) |cc| {
        try std.testing.expectEqual(@as(?CcEvent, null), ml.process_cc(@intCast(cc), 64));
    }
}

test "cancel_learn exits without mapping" {
    var ml = MidiLearn{};
    ml.start_learn(42, 0.0, 1.0);
    try std.testing.expect(ml.learn_mode);

    ml.cancel_learn();
    try std.testing.expect(!ml.learn_mode);
    try std.testing.expectEqual(@as(?ParamId, null), ml.target_param);

    // CC1 should still be unmapped
    try std.testing.expectEqual(@as(?CcEvent, null), ml.process_cc(1, 64));
}

test "unmap removes single mapping" {
    var ml = MidiLearn{};
    ml.start_learn(42, 0.0, 1.0);
    _ = ml.process_cc(1, 0);

    try std.testing.expect(ml.cc_map[1] != null);
    try std.testing.expectEqual(@as(ParamId, 42), ml.cc_map[1].?.param_id);
    ml.unmap(1);
    try std.testing.expectEqual(@as(?CcMapping, null), ml.cc_map[1]);
    try std.testing.expectEqual(@as(?CcEvent, null), ml.process_cc(1, 64));
}

test "clear_all removes all mappings" {
    var ml = MidiLearn{};
    ml.start_learn(10, 0.0, 1.0);
    _ = ml.process_cc(1, 0);
    ml.start_learn(20, 0.0, 1.0);
    _ = ml.process_cc(7, 0);

    try std.testing.expectEqual(@as(u8, 2), ml.mapped_count());
    ml.clear_all();
    try std.testing.expectEqual(@as(u8, 0), ml.mapped_count());
}

test "Launchkey InControl SysEx format" {
    // Verify InControl on message matches Novation spec
    try std.testing.expectEqual(@as(u8, 0xF0), Launchkey.incontrol_on[0]); // SysEx start
    try std.testing.expectEqual(@as(u8, 0x00), Launchkey.incontrol_on[1]); // Novation manufacturer
    try std.testing.expectEqual(@as(u8, 0x20), Launchkey.incontrol_on[2]);
    try std.testing.expectEqual(@as(u8, 0x29), Launchkey.incontrol_on[3]);
    try std.testing.expectEqual(@as(u8, 0x40), Launchkey.incontrol_on[6]); // InControl ON
    try std.testing.expectEqual(@as(u8, 0xF7), Launchkey.incontrol_on[7]); // SysEx end

    try std.testing.expectEqual(@as(u8, 0x00), Launchkey.incontrol_off[6]); // InControl OFF
}

test "Launchkey LED feedback message format" {
    const msg = Launchkey.led_feedback(0, 127);
    try std.testing.expectEqual(@as(u8, 0x9F), msg[0]); // Note On, channel 16
    try std.testing.expectEqual(@as(u8, 0x15), msg[1]); // knob 0 note
    try std.testing.expectEqual(@as(u8, 127), msg[2]); // velocity/color

    const msg2 = Launchkey.led_feedback(7, 0);
    try std.testing.expectEqual(@as(u8, 0x9F), msg2[0]);
    try std.testing.expectEqual(@as(u8, 0x1C), msg2[1]); // knob 7 note (0x15 + 7)
    try std.testing.expectEqual(@as(u8, 0), msg2[2]);
}

test "Launchkey auto_map_knobs maps 8 consecutive params" {
    var ml = MidiLearn{};
    Launchkey.auto_map_knobs(&ml, 100);

    // 8 knobs mapped to params 100..107
    try std.testing.expectEqual(@as(u8, 8), ml.mapped_count());
    for (Launchkey.knob_ccs, 0..) |cc, i| {
        try std.testing.expect(ml.cc_map[cc] != null);
        try std.testing.expectEqual(@as(ParamId, 100 + @as(u32, @intCast(i))), ml.cc_map[cc].?.param_id);
    }

    // Dispatch through knob 0 (CC21) → param 100
    const r = ml.process_cc(Launchkey.knob_ccs[0], 64);
    try std.testing.expect(r != null);
    try std.testing.expectEqual(@as(ParamId, 100), r.?.param_id);
}

test "reassign: learning same CC overwrites previous mapping" {
    var ml = MidiLearn{};

    // Map CC1 → param 10
    ml.start_learn(10, 0.0, 1.0);
    _ = ml.process_cc(1, 0);
    try std.testing.expect(ml.cc_map[1] != null);
    try std.testing.expectEqual(@as(ParamId, 10), ml.cc_map[1].?.param_id);

    // Remap CC1 → param 20
    ml.start_learn(20, 0.0, 1.0);
    _ = ml.process_cc(1, 0);
    try std.testing.expectEqual(@as(ParamId, 20), ml.cc_map[1].?.param_id);
    try std.testing.expectEqual(@as(u8, 1), ml.mapped_count());
}

// ── Benchmarks ───────────────────────────────────────────────────────

test "benchmark: MIDI-Learn start" {
    var ml = MidiLearn{};

    // Warmup
    for (0..1000) |i| ml.start_learn(@intCast(i % 1024), 0.0, 1.0);

    const runs = 5;
    const iters = 100_000;
    var times: [runs]u64 = undefined;
    for (&times) |*t| {
        var timer = try std.time.Timer.start();
        for (0..iters) |i| {
            ml.start_learn(@intCast(i % 1024), 0.0, 1.0);
        }
        t.* = timer.read();
        std.mem.doNotOptimizeAway(&ml);
    }
    std.mem.sortUnstable(u64, &times, {}, std.sort.asc(u64));
    const median_ns = @as(f64, @floatFromInt(times[runs / 2]));
    const per_op = median_ns / @as(f64, iters);

    std.debug.print("\n  [WP-132] MIDI-Learn start — {d} ops, {d} Runs\n", .{ iters, runs });
    std.debug.print("    median: {d:.1}ns/op\n", .{per_op});
    std.debug.print("    Threshold: < 1000ns\n", .{});

    try std.testing.expect(per_op < 1000.0);
}

test "benchmark: CC assign (learn mode)" {
    var ml = MidiLearn{};

    const runs = 5;
    const iters = 100_000;
    var times: [runs]u64 = undefined;
    for (&times) |*t| {
        var timer = try std.time.Timer.start();
        for (0..iters) |i| {
            ml.start_learn(@intCast(i % 1024), 0.0, 1.0);
            std.mem.doNotOptimizeAway(ml.process_cc(@intCast(i % 128), 64));
        }
        t.* = timer.read();
    }
    std.mem.sortUnstable(u64, &times, {}, std.sort.asc(u64));
    const median_ns = @as(f64, @floatFromInt(times[runs / 2]));
    const per_op = median_ns / @as(f64, iters);

    std.debug.print("\n  [WP-132] CC assign (learn) — {d} ops, {d} Runs\n", .{ iters, runs });
    std.debug.print("    median: {d:.1}ns/op\n", .{per_op});
    std.debug.print("    Threshold: < 500ns\n", .{});

    try std.testing.expect(per_op < 500.0);
}

test "benchmark: CC dispatch (hot path)" {
    var ml = MidiLearn{};
    // Pre-map all 128 CCs with range 0-1
    for (0..128) |cc| ml.cc_map[cc] = .{ .param_id = @intCast(cc), .min = 0.0, .max = 1.0 };

    // Warmup
    for (0..1000) |i| _ = ml.process_cc(@intCast(i % 128), 64);

    const runs = 5;
    const iters = 100_000;
    var times: [runs]u64 = undefined;
    for (&times) |*t| {
        var checksum: u64 = 0;
        var timer = try std.time.Timer.start();
        for (0..iters) |i| {
            const event = ml.process_cc(@intCast(i % 128), @intCast(i % 128)).?;
            checksum +%= event.param_id;
            checksum +%= @as(u64, @intFromFloat(event.value * 127.0));
        }
        t.* = timer.read();
        std.mem.doNotOptimizeAway(checksum);
    }
    std.mem.sortUnstable(u64, &times, {}, std.sort.asc(u64));
    const median_ns = @as(f64, @floatFromInt(times[runs / 2]));
    const per_op = median_ns / @as(f64, iters);

    std.debug.print("\n  [WP-132] CC dispatch (hot path) — {d} ops, {d} Runs\n", .{ iters, runs });
    std.debug.print("    median: {d:.1}ns/op\n", .{per_op});
    std.debug.print("    Threshold: < 250ns\n", .{});

    // In debug mode, just warn — CI runner may be slower than dev hardware.
    // Release mode enforces the threshold.
    if (@import("builtin").mode != .Debug) {
        try std.testing.expect(per_op < 250.0);
    }
}

test "benchmark: Launchkey InControl init" {
    // InControl activation is just reading a const SysEx array — effectively free.
    // Measure access time to verify no hidden cost.
    const runs = 5;
    const iters = 100_000;
    var times: [runs]u64 = undefined;
    for (&times) |*t| {
        var sum: u32 = 0;
        var timer = try std.time.Timer.start();
        for (0..iters) |_| {
            sum +%= Launchkey.incontrol_on[6];
            sum +%= Launchkey.led_feedback(3, 64)[2];
        }
        t.* = timer.read();
        std.mem.doNotOptimizeAway(&sum);
    }
    std.mem.sortUnstable(u64, &times, {}, std.sort.asc(u64));
    const median_ns = @as(f64, @floatFromInt(times[runs / 2]));
    const per_op = median_ns / @as(f64, iters);

    std.debug.print("\n  [WP-132] Launchkey InControl init — {d} ops, {d} Runs\n", .{ iters, runs });
    std.debug.print("    median: {d:.1}ns/op\n", .{per_op});
    std.debug.print("    Threshold: < 100ms (trivial — const SysEx)\n", .{});

    // Far under 100ms — this is nanoseconds
    try std.testing.expect(per_op < 1000.0);
}

test "midi learn: init_on_zero on zero memory is what .{} is (WP-090)" {
    const from_zero = try std.testing.allocator.create(MidiLearn);
    defer std.testing.allocator.destroy(from_zero);
    @memset(std.mem.asBytes(from_zero), 0);
    from_zero.init_on_zero();
    var plain: MidiLearn = .{};
    try std.testing.expectEqual(plain.target_max, from_zero.target_max);
    try std.testing.expectEqual(plain.learn_mode, from_zero.learn_mode);
    try std.testing.expect(from_zero.target_param == null);
    for (from_zero.cc_map, from_zero.shown) |a, b| try std.testing.expect(a == null and b == null);
    // The queue works as a new one: 64 commands in, the 65th refused, all out in order.
    for (0..64) |k| try std.testing.expect(from_zero.post(.{ .map = .{ .cc = @intCast(k), .mapping = .{ .param_id = 1, .min = 0, .max = 1 } } }));
    try std.testing.expect(!from_zero.post(.cancel));
    for (0..64) |k| {
        const c = from_zero.commands.pop() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u7, @intCast(k)), c.map.cc);
    }
    try std.testing.expect(from_zero.commands.pop() == null);
    _ = &plain;
}

test "midi learn: other threads see what is learned, which controllers moved, and can unmap one (#540)" {
    var ml = MidiLearn{};
    try std.testing.expectEqual(@as(?ParamId, null), ml.learning());

    // Learning is shown while it lasts, and ends with the first controller.
    try std.testing.expect(ml.post(.{ .start = .{ .param_id = 1031, .min = 20, .max = 20000 } }));
    ml.apply_commands();
    try std.testing.expectEqual(@as(?ParamId, 1031), ml.learning());
    const before = ml.applied[21].load(.acquire);
    _ = ml.process_cc(21, 64);
    try std.testing.expectEqual(@as(?ParamId, null), ml.learning());
    try std.testing.expectEqual(before +% 1, ml.applied[21].load(.acquire));

    // A mapped controller counts each time it is applied; another does not.
    _ = ml.process_cc(21, 100);
    _ = ml.process_cc(21, 101);
    try std.testing.expectEqual(before +% 3, ml.applied[21].load(.acquire));
    _ = ml.process_cc(22, 5);
    try std.testing.expectEqual(@as(u32, 0), ml.applied[22].load(.acquire));

    // Unmapped from another thread: the mapping is gone and shown gone.
    try std.testing.expect(ml.post(.{ .unmap = 21 }));
    ml.apply_commands();
    try std.testing.expectEqual(@as(?CcEvent, null), ml.process_cc(21, 64));
    var map: [128]?CcMapping = undefined;
    try std.testing.expect(ml.mappings(&map));
    try std.testing.expectEqual(@as(?CcMapping, null), map[21]);

    // A cancelled learn is shown ended.
    try std.testing.expect(ml.post(.{ .start = .{ .param_id = 7, .min = 0, .max = 1 } }));
    ml.apply_commands();
    try std.testing.expect(ml.post(.cancel));
    ml.apply_commands();
    try std.testing.expectEqual(@as(?ParamId, null), ml.learning());
}
