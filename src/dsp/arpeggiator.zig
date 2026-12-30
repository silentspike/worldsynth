const std = @import("std");
const builtin = @import("builtin");

// ── Arpeggiator (WP-073) ──────────────────────────────────────────
// Beat-based arpeggiator with 4 modes, ratchet, probability, swing.
// Max 16 held notes (preallocated). Deterministic via xorshift32.
// Zero heap allocation. Tempo-sync via NoteDivision.

// ── xorshift32 PRNG (reused from lfo.zig pattern) ────────────────

inline fn xorshift32(state: u32) u32 {
    var s = state;
    s ^= s << 13;
    s ^= s >> 17;
    s ^= s << 5;
    return s;
}

/// Convert xorshift32 state to f32 in [0, 1).
inline fn xorshift_f32(state: u32) f32 {
    return @as(f32, @floatFromInt(state >> 1)) * (1.0 / 2147483648.0);
}

// ── Note Division (beat-based timing) ─────────────────────────────

pub const NoteDivision = enum(u3) {
    whole, // 4 beats
    half, // 2 beats
    quarter, // 1 beat
    eighth, // 1/2 beat
    sixteenth, // 1/4 beat
    dotted_eighth, // 3/4 beat
    triplet_quarter, // 2/3 beat

    pub fn beats(self: NoteDivision) f64 {
        return switch (self) {
            .whole => 4.0,
            .half => 2.0,
            .quarter => 1.0,
            .eighth => 0.5,
            .sixteenth => 0.25,
            .dotted_eighth => 0.75,
            .triplet_quarter => 2.0 / 3.0,
        };
    }
};

// ── Arpeggiator ───────────────────────────────────────────────────

pub const ArpMode = enum(u2) { up, down, up_down, random };

pub const ArpEvent = struct {
    note: u8,
    velocity: u8,
    is_ratchet: bool,
};

pub const MAX_HELD: u8 = 16;

pub const Arpeggiator = struct {
    const Self = @This();

    held_notes: [MAX_HELD]u8 = .{0} ** MAX_HELD,
    held_velocities: [MAX_HELD]u8 = .{0} ** MAX_HELD,
    note_count: u8 = 0,
    mode: ArpMode = .up,
    rate: NoteDivision = .eighth,
    swing: f32 = 0.0, // 0.0..1.0
    ratchet_count: u8 = 1, // 1 = normal, 2-4 = ratchet subdivisions
    probability: f32 = 1.0, // 0.0..1.0 (1.0 = always play)
    current_step: u16 = 0,
    direction: i8 = 1, // 1 or -1 for up_down bounce
    last_beat_pos: f64 = -1.0,
    rng_state: u32 = 0x12345678,

    // ── Playing (see advance) ──
    /// How many octaves the held notes are played over, 1 to 3.
    octaves: u8 = 1,
    /// The share of its (sub-)step a note sounds, 0.05 to 1. At 1 it ends
    /// where the next begins.
    gate: f32 = 0.75,
    /// Length of a step in beats (see STEP_BEATS).
    step_beats: f64 = 0.5,
    running: bool = false,
    /// The host's timeline is the clock (#537): the steps lie on its grid.
    synced: bool = false,
    /// Synced, the step after the first goes to the grid.
    snap_next: bool = false,
    next_at: f64 = 0.0, // beat of the next (sub-)step
    sub_len: f64 = 0.0, // length of the sub-steps of the step in progress
    next_sub: u8 = 0, // which sub-step of its step comes next
    step_index: u64 = 0, // how many steps have begun
    step_note: u8 = 0,
    step_velocity: u8 = 0,
    step_plays: bool = false,
    sounding: ?u8 = null,
    off_at: f64 = 0.0,

    /// Add a held note (insertion-sorted ascending by pitch).
    pub fn note_on(self: *Self, note: u8, velocity: u8) void {
        if (self.note_count >= MAX_HELD) return;

        // Find insertion point (ascending order).
        var pos: u8 = self.note_count;
        for (0..self.note_count) |i| {
            if (self.held_notes[i] == note) return; // already held
            if (self.held_notes[i] > note) {
                pos = @intCast(i);
                break;
            }
        }

        // Shift right to make room.
        var j: u8 = self.note_count;
        while (j > pos) : (j -= 1) {
            self.held_notes[j] = self.held_notes[j - 1];
            self.held_velocities[j] = self.held_velocities[j - 1];
        }
        self.held_notes[pos] = note;
        self.held_velocities[pos] = velocity;
        self.note_count += 1;
    }

    pub fn holds(self: *const Self, note: u8) bool {
        for (self.held_notes[0..self.note_count]) |held| {
            if (held == note) return true;
        }
        return false;
    }

    /// Remove a held note, compacting the array.
    pub fn note_off(self: *Self, note: u8) void {
        for (0..self.note_count) |i| {
            if (self.held_notes[i] == note) {
                // Shift left.
                var j: usize = i;
                while (j + 1 < self.note_count) : (j += 1) {
                    self.held_notes[j] = self.held_notes[j + 1];
                    self.held_velocities[j] = self.held_velocities[j + 1];
                }
                self.note_count -= 1;
                self.held_notes[self.note_count] = 0;
                self.held_velocities[self.note_count] = 0;
                return;
            }
        }
    }

    /// Process one beat tick. Returns an ArpEvent if a note should fire, null otherwise.
    /// beat_pos is the current position in beats (monotonically increasing).
    pub fn process_tick(self: *Self, beat_pos: f64) ?ArpEvent {
        if (self.note_count == 0) return null;

        const step_beats = self.rate.beats();

        // Apply swing: shift odd steps forward by swing * step_beats * 0.5.
        const current_tick = @as(u64, @intFromFloat(@floor(beat_pos / step_beats)));
        const is_odd = (current_tick & 1) == 1;
        const swing_offset: f64 = if (is_odd) @as(f64, @floatCast(self.swing)) * step_beats * 0.5 else 0.0;
        const tick_start = @as(f64, @floatFromInt(current_tick)) * step_beats + swing_offset;

        // Detect tick crossing: last_beat_pos was before tick_start, now we're at or past it.
        const fired = self.last_beat_pos < tick_start and beat_pos >= tick_start;
        self.last_beat_pos = beat_pos;

        if (!fired) return null;

        // Probability check.
        if (self.probability < 1.0) {
            self.rng_state = xorshift32(self.rng_state);
            if (xorshift_f32(self.rng_state) >= self.probability) {
                self.advance_step();
                return null;
            }
        }

        const event = self.get_current_event();
        self.advance_step();
        return event;
    }

    /// Get the ArpEvent for the current step without advancing.
    fn get_current_event(self: *const Self) ArpEvent {
        const idx = self.get_note_index();
        return .{
            .note = self.held_notes[idx],
            .velocity = self.held_velocities[idx],
            .is_ratchet = self.ratchet_count > 1,
        };
    }

    /// Get the note index for the current step based on mode.
    fn get_note_index(self: *const Self) usize {
        const n: usize = self.note_count;
        return switch (self.mode) {
            .up => self.current_step % n,
            .down => n - 1 - (self.current_step % n),
            .up_down => blk: {
                if (n <= 1) break :blk 0;
                // Cycle length for up_down: 2*(n-1) — e.g., 4 notes: 0,1,2,3,2,1 = 6 steps.
                const cycle = 2 * (n - 1);
                const pos = self.current_step % cycle;
                break :blk if (pos < n) pos else cycle - pos;
            },
            .random => blk: {
                // Use current rng_state to pick a note (deterministic given seed).
                break :blk @as(usize, self.rng_state) % n;
            },
        };
    }

    /// Advance the step counter and update direction for up_down.
    fn advance_step(self: *Self) void {
        if (self.mode == .random) {
            self.rng_state = xorshift32(self.rng_state);
        }
        self.current_step +%= 1;
    }

    /// Its chance (random order, probability) from its start, the steps as
    /// they are (#513, Engine.reset_chance).
    pub fn reset_chance(self: *Self) void {
        self.rng_state = 0x12345678;
    }

    /// Reset to initial step.
    pub fn reset(self: *Self) void {
        self.current_step = 0;
        self.direction = 1;
        self.last_beat_pos = -1.0;
        self.rng_state = 0x12345678;
    }

    // ── Playing ──────────────────────────────────────────────────────

    /// The step lengths the rate control chooses from, in beats: whole
    /// note to thirty-second, with the eighth triplet between eighth and
    /// sixteenth. The middle of the control is the eighth.
    pub const STEP_BEATS = [_]f64{ 4.0, 2.0, 1.0, 0.5, 1.0 / 3.0, 0.25, 0.125 };

    pub const TimedEvent = struct {
        /// Where in the stretch that was asked for, in beats.
        beat: f64,
        note: u8,
        velocity: u8,
        on: bool,
    };

    /// More than any block holds: at 300 bpm, thirty-seconds with four
    /// ratchets are 160 notes a second, less than one in a block of 128.
    pub const MAX_EVENTS: usize = 16;

    /// The note-ons and note-offs between `from` (included) and `to`
    /// (excluded), in the order they sound. Called block after block with
    /// stretches that follow one another; how the time is cut into
    /// stretches changes nothing in what comes out.
    ///
    /// The first key that is pressed sounds at once and sets the grid; with
    /// all keys up the arpeggiator stops, and the next key starts it anew.
    /// A step is divided evenly into its ratchets; swing makes the even
    /// steps longer and the odd ones shorter by the same amount, so two
    /// steps together keep their length. Every note that was started is
    /// ended: after its gate, or where the next one begins, or when the
    /// keys go up.
    pub fn advance(self: *Self, from: f64, to: f64, out: *[MAX_EVENTS]TimedEvent) usize {
        var count: usize = 0;
        if (self.note_count == 0) {
            if (self.sounding) |note| {
                out[count] = .{ .beat = from, .note = note, .velocity = 0, .on = false };
                count += 1;
                self.sounding = null;
            }
            self.running = false;
            return count;
        }
        if (!self.running) {
            self.running = true;
            // The first key sounds at once; synced, the step after it
            // falls on the grid of the host's timeline.
            self.snap_next = self.synced;
            self.next_at = from;
            self.next_sub = 0;
            self.step_index = 0;
            self.current_step = 0;
        }
        while (count + 2 <= MAX_EVENTS) {
            if (self.sounding) |note| {
                if (self.off_at < to and self.off_at <= self.next_at) {
                    out[count] = .{ .beat = @max(self.off_at, from), .note = note, .velocity = 0, .on = false };
                    count += 1;
                    self.sounding = null;
                    continue;
                }
            }
            if (self.next_at >= to) break;
            const at = @max(self.next_at, from);
            if (self.next_sub == 0) self.begin_step();
            if (self.step_plays) {
                if (self.sounding) |note| {
                    out[count] = .{ .beat = at, .note = note, .velocity = 0, .on = false };
                    count += 1;
                }
                out[count] = .{ .beat = at, .note = self.step_note, .velocity = self.step_velocity, .on = true };
                count += 1;
                self.sounding = self.step_note;
                self.off_at = self.next_at + self.sub_len * @as(f64, std.math.clamp(self.gate, 0.05, 1.0));
            }
            self.next_at += self.sub_len;
            self.next_sub += 1;
            if (self.next_sub >= @max(self.ratchet_count, 1)) {
                self.next_sub = 0;
                if (self.snap_next) {
                    self.snap_next = false;
                    self.to_grid(at);
                }
            }
        }
        return count;
    }

    /// The beat of the next note-on or note-off, if one is to come. What is
    /// due at once (the first key, all keys up) is at minus infinity. The
    /// engine starts a stretch of the block there, so that every note
    /// begins on its own sample (#537).
    pub fn next_event_beat(self: *const Self) ?f64 {
        if (self.note_count == 0) return if (self.sounding != null) -std.math.inf(f64) else null;
        if (!self.running) return -std.math.inf(f64);
        var at = self.next_at;
        if (self.sounding != null) at = @min(at, self.off_at);
        return at;
    }

    /// The grid of the steps on the host's timeline: a step, or two when
    /// swung (the even step of a pair is the longer one).
    fn grid_beats(self: *const Self) f64 {
        return if (self.swing > 0.0) 2.0 * self.step_beats else self.step_beats;
    }

    /// The next step on the first point of the grid after `beat`, as the
    /// first of a pair.
    fn to_grid(self: *Self, beat: f64) void {
        const grid = self.grid_beats();
        if (!(grid > 0.0)) return;
        self.next_at = (@floor(beat / grid + 1e-9) + 1.0) * grid;
        self.next_sub = 0;
        self.step_index = 0;
    }

    /// The host's timeline stands at `beat` where the arpeggiator's own
    /// count stood elsewhere (the transport started, jumped, or a loop came
    /// round, #537): a note that sounds ends there, and the next step falls
    /// on the grid. Without it the next step waited until the timeline came
    /// back to where the old one would have been.
    pub fn relocate(self: *Self, beat: f64) void {
        if (!self.running) return;
        if (self.sounding != null) self.off_at = @min(self.off_at, beat);
        self.snap_next = false;
        const grid = self.grid_beats();
        if (!(grid > 0.0)) return;
        // On a point of the grid it plays there; else on the next one.
        const on = @abs(beat / grid - @round(beat / grid)) < 1e-6;
        self.next_at = if (on) @round(beat / grid) * grid else (@floor(beat / grid) + 1.0) * grid;
        self.next_sub = 0;
        self.step_index = 0;
    }

    /// What the step that begins plays, and how long its sub-steps are.
    fn begin_step(self: *Self) void {
        const swing: f64 = std.math.clamp(self.swing, 0.0, 1.0);
        const even = (self.step_index & 1) == 0;
        const length = self.step_beats * (if (even) 1.0 + 0.5 * swing else 1.0 - 0.5 * swing);
        self.sub_len = length / @as(f64, @floatFromInt(@max(self.ratchet_count, 1)));
        self.step_index += 1;

        self.step_plays = true;
        if (self.probability < 1.0) {
            self.rng_state = xorshift32(self.rng_state);
            self.step_plays = xorshift_f32(self.rng_state) < self.probability;
        }
        const held: usize = self.note_count;
        const total = held * @max(@as(usize, self.octaves), 1);
        const place: usize = switch (self.mode) {
            .up => self.current_step % total,
            .down => total - 1 - (self.current_step % total),
            .up_down => blk: {
                if (total <= 1) break :blk 0;
                const cycle = 2 * (total - 1);
                const pos = self.current_step % cycle;
                break :blk if (pos < total) pos else cycle - pos;
            },
            .random => @as(usize, self.rng_state) % total,
        };
        var note: u32 = @as(u32, self.held_notes[place % held]) + 12 * @as(u32, @intCast(place / held));
        while (note > 127) note -= 12;
        self.step_note = @intCast(note);
        self.step_velocity = self.held_velocities[place % held];
        self.advance_step();
    }

    /// Set seed for deterministic random patterns.
    pub fn set_seed(self: *Self, seed: u32) void {
        self.rng_state = if (seed == 0) 1 else seed;
    }
};

// ── Tests ──────────────────────────────────────────────────────────

test "AC-1: Up-Pattern C4 E4 G4 C5" {
    var t = try std.time.Timer.start();

    var arp = Arpeggiator{};
    arp.note_on(60, 100); // C4
    arp.note_on(64, 90); // E4
    arp.note_on(67, 80); // G4
    arp.note_on(72, 70); // C5
    arp.mode = .up;
    arp.rate = .quarter;
    arp.probability = 1.0;

    const expected = [_]u8{ 60, 64, 67, 72 };
    for (expected, 0..) |exp, i| {
        const beat: f64 = @as(f64, @floatFromInt(i)) * 1.0; // quarter = 1 beat
        const ev = arp.process_tick(beat);
        try std.testing.expect(ev != null);
        try std.testing.expectEqual(exp, ev.?.note);
    }

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-073] AC-1: Up-Pattern PASS [{d:.2}ms]\n", .{elapsed});
}

test "AC-2: Ratchet 2x sets is_ratchet" {
    var t = try std.time.Timer.start();

    var arp = Arpeggiator{};
    arp.note_on(60, 100);
    arp.ratchet_count = 2;
    arp.rate = .quarter;

    const ev = arp.process_tick(0.0);
    try std.testing.expect(ev != null);
    try std.testing.expect(ev.?.is_ratchet);

    // ratchet_count = 1 should NOT set is_ratchet.
    arp.reset();
    arp.ratchet_count = 1;
    const ev2 = arp.process_tick(0.0);
    try std.testing.expect(ev2 != null);
    try std.testing.expect(!ev2.?.is_ratchet);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-073] AC-2: Ratchet PASS [{d:.2}ms]\n", .{elapsed});
}

test "AC-3: Swing shifts off-beat notes" {
    var t = try std.time.Timer.start();

    var arp = Arpeggiator{};
    arp.note_on(60, 100);
    arp.note_on(64, 100);
    arp.rate = .eighth; // 0.5 beats
    arp.swing = 0.5;

    // Beat 0.0: on-beat tick (even) — should fire.
    const ev0 = arp.process_tick(0.0);
    try std.testing.expect(ev0 != null);

    // Beat 0.5: off-beat would normally fire, but swing=0.5 shifts it to 0.625.
    // At exactly 0.5 it should NOT fire yet.
    const ev1 = arp.process_tick(0.5);
    try std.testing.expect(ev1 == null);

    // Beat 0.625: the swung tick — should fire now.
    const ev2 = arp.process_tick(0.625);
    try std.testing.expect(ev2 != null);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-073] AC-3: Swing PASS [{d:.2}ms]\n", .{elapsed});
}

test "AC-N1: No notes held returns null" {
    var t = try std.time.Timer.start();

    var arp = Arpeggiator{};
    const ev = arp.process_tick(0.0);
    try std.testing.expect(ev == null);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-073] AC-N1: No notes → null PASS [{d:.2}ms]\n", .{elapsed});
}

test "AC-N2: probability=0 skips all notes" {
    var t = try std.time.Timer.start();

    var arp = Arpeggiator{};
    arp.note_on(60, 100);
    arp.note_on(64, 100);
    arp.probability = 0.0;
    arp.rate = .quarter;

    // Process 8 ticks — all should be skipped.
    var any_fired = false;
    for (0..8) |i| {
        const beat: f64 = @as(f64, @floatFromInt(i)) * 1.0;
        if (arp.process_tick(beat) != null) any_fired = true;
    }
    try std.testing.expect(!any_fired);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-073] AC-N2: probability=0 PASS [{d:.2}ms]\n", .{elapsed});
}

test "down mode: C5 G4 E4 C4" {
    var t = try std.time.Timer.start();

    var arp = Arpeggiator{};
    arp.note_on(60, 100); // C4
    arp.note_on(64, 90); // E4
    arp.note_on(67, 80); // G4
    arp.note_on(72, 70); // C5
    arp.mode = .down;
    arp.rate = .quarter;

    const expected = [_]u8{ 72, 67, 64, 60 };
    for (expected, 0..) |exp, i| {
        const beat: f64 = @as(f64, @floatFromInt(i)) * 1.0;
        const ev = arp.process_tick(beat);
        try std.testing.expect(ev != null);
        try std.testing.expectEqual(exp, ev.?.note);
    }

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-073] Down mode PASS [{d:.2}ms]\n", .{elapsed});
}

test "up_down mode: direction flip" {
    var t = try std.time.Timer.start();

    var arp = Arpeggiator{};
    arp.note_on(60, 100); // C4
    arp.note_on(64, 90); // E4
    arp.note_on(67, 80); // G4
    arp.mode = .up_down;
    arp.rate = .quarter;

    // up_down cycle for 3 notes: 0,1,2,1 = 4 steps, then repeats.
    const expected = [_]u8{ 60, 64, 67, 64, 60, 64 };
    for (expected, 0..) |exp, i| {
        const beat: f64 = @as(f64, @floatFromInt(i)) * 1.0;
        const ev = arp.process_tick(beat);
        try std.testing.expect(ev != null);
        try std.testing.expectEqual(exp, ev.?.note);
    }

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-073] Up-Down mode PASS [{d:.2}ms]\n", .{elapsed});
}

test "note_sort: insertion sort keeps held_notes ascending" {
    var t = try std.time.Timer.start();

    var arp = Arpeggiator{};
    arp.note_on(67, 80); // G4
    arp.note_on(60, 100); // C4
    arp.note_on(72, 70); // C5
    arp.note_on(64, 90); // E4

    try std.testing.expectEqual(@as(u8, 4), arp.note_count);
    try std.testing.expectEqual(@as(u8, 60), arp.held_notes[0]);
    try std.testing.expectEqual(@as(u8, 64), arp.held_notes[1]);
    try std.testing.expectEqual(@as(u8, 67), arp.held_notes[2]);
    try std.testing.expectEqual(@as(u8, 72), arp.held_notes[3]);

    // Remove middle note.
    arp.note_off(64);
    try std.testing.expectEqual(@as(u8, 3), arp.note_count);
    try std.testing.expectEqual(@as(u8, 60), arp.held_notes[0]);
    try std.testing.expectEqual(@as(u8, 67), arp.held_notes[1]);
    try std.testing.expectEqual(@as(u8, 72), arp.held_notes[2]);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-073] note_sort PASS [{d:.2}ms]\n", .{elapsed});
}

test "benchmark: arpeggiator tick latency" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;

    var arp = Arpeggiator{};
    arp.note_on(60, 100);
    arp.note_on(64, 90);
    arp.note_on(67, 80);
    arp.note_on(72, 70);
    arp.rate = .sixteenth;

    // Benchmark: Up-Pattern 4 notes.
    const iters: usize = if (strict) 100_000 else 10_000;
    var timer = try std.time.Timer.start();

    for (0..iters) |i| {
        const beat: f64 = @as(f64, @floatFromInt(i)) * 0.25; // sixteenth = 0.25 beats
        const ev = arp.process_tick(beat);
        std.mem.doNotOptimizeAway(&ev);
    }

    const elapsed_ns = timer.read();
    const ns_per_tick = elapsed_ns / iters;

    const budget_up: u64 = if (strict) 200 else 10_000;
    const pass_up = ns_per_tick < budget_up;

    // Benchmark: Random 8 notes.
    arp.reset();
    arp.mode = .random;
    arp.note_on(48, 100);
    arp.note_on(55, 100);
    arp.note_on(62, 100);
    arp.note_on(69, 100);
    timer = try std.time.Timer.start();

    for (0..iters) |i| {
        const beat: f64 = @as(f64, @floatFromInt(i)) * 0.25;
        const ev = arp.process_tick(beat);
        std.mem.doNotOptimizeAway(&ev);
    }

    const ns_random = timer.read() / iters;
    const budget_random: u64 = if (strict) 300 else 15_000;
    const pass_random = ns_random < budget_random;

    // Benchmark: Ratchet 3x.
    arp.reset();
    arp.mode = .up;
    arp.ratchet_count = 3;
    timer = try std.time.Timer.start();

    for (0..iters) |i| {
        const beat: f64 = @as(f64, @floatFromInt(i)) * 0.25;
        const ev = arp.process_tick(beat);
        std.mem.doNotOptimizeAway(&ev);
    }

    const ns_ratchet = timer.read() / iters;
    const budget_ratchet: u64 = if (strict) 400 else 20_000;
    const pass_ratchet = ns_ratchet < budget_ratchet;

    std.debug.print("\n[WP-073] benchmark: up={}ns (budget: {}ns) {s}, random={}ns (budget: {}ns) {s}, ratchet={}ns (budget: {}ns) {s}\n", .{
        ns_per_tick, budget_up,      if (pass_up) "PASS" else "<<< FAIL >>>",
        ns_random,   budget_random,  if (pass_random) "PASS" else "<<< FAIL >>>",
        ns_ratchet,  budget_ratchet, if (pass_ratchet) "PASS" else "<<< FAIL >>>",
    });

    if (strict) {
        try std.testing.expect(pass_up);
        try std.testing.expect(pass_random);
        try std.testing.expect(pass_ratchet);
    }
}

// ── Playing (advance) ──────────────────────────────────────────────

const Played = struct {
    events: [256]Arpeggiator.TimedEvent = undefined,
    count: usize = 0,

    fn run(self: *Played, arp: *Arpeggiator, from: f64, to: f64, stretch: f64) void {
        var out: [Arpeggiator.MAX_EVENTS]Arpeggiator.TimedEvent = undefined;
        var at = from;
        while (at < to) {
            const end = @min(at + stretch, to);
            const n = arp.advance(at, end, &out);
            for (out[0..n]) |event| {
                self.events[self.count] = event;
                self.count += 1;
            }
            at = end;
        }
    }

    fn ons(self: *const Played, notes: []u8, beats: []f64) usize {
        var n: usize = 0;
        for (self.events[0..self.count]) |event| {
            if (!event.on) continue;
            notes[n] = event.note;
            beats[n] = event.beat;
            n += 1;
        }
        return n;
    }
};

fn chord(arp: *Arpeggiator) void {
    arp.note_on(60, 100);
    arp.note_on(64, 90);
    arp.note_on(67, 80);
}

test "arp plays: up over two octaves, each note on its step, the first at once" {
    var arp = Arpeggiator{};
    chord(&arp);
    arp.octaves = 2;
    arp.step_beats = 0.5;
    var played = Played{};
    played.run(&arp, 10.0, 14.0, 0.01);
    var notes: [64]u8 = undefined;
    var beats: [64]f64 = undefined;
    const n = played.ons(&notes, &beats);
    try std.testing.expectEqual(@as(usize, 8), n);
    try std.testing.expectEqualSlices(u8, &.{ 60, 64, 67, 72, 76, 79, 60, 64 }, notes[0..8]);
    for (beats[0..n], 0..) |beat, i| try std.testing.expectApproxEqAbs(10.0 + 0.5 * @as(f64, @floatFromInt(i)), beat, 1e-9);
}

test "arp plays: every note ends after its gate, and at a gate of 1 where the next begins" {
    for ([_]f32{ 0.25, 0.75, 1.0 }) |gate| {
        var arp = Arpeggiator{};
        chord(&arp);
        arp.gate = gate;
        var played = Played{};
        played.run(&arp, 0.0, 3.0, 0.013);
        var sounding: ?u8 = null;
        var began: f64 = 0.0;
        var ended: usize = 0;
        for (played.events[0..played.count]) |event| {
            if (event.on) {
                try std.testing.expect(sounding == null); // never two at once
                sounding = event.note;
                began = event.beat;
            } else {
                try std.testing.expectEqual(sounding.?, event.note);
                try std.testing.expectApproxEqAbs(began + 0.5 * @as(f64, gate), event.beat, 1e-9);
                sounding = null;
                ended += 1;
            }
        }
        try std.testing.expect(ended >= 5);
    }
}

test "arp plays: ratchets divide a step evenly and repeat its note" {
    var arp = Arpeggiator{};
    chord(&arp);
    arp.ratchet_count = 3;
    arp.step_beats = 1.0;
    var played = Played{};
    played.run(&arp, 0.0, 2.999, 0.007);
    var notes: [64]u8 = undefined;
    var beats: [64]f64 = undefined;
    const n = played.ons(&notes, &beats);
    try std.testing.expectEqualSlices(u8, &.{ 60, 60, 60, 64, 64, 64, 67, 67, 67 }, notes[0..n]);
    for (beats[0..n], 0..) |beat, i| try std.testing.expectApproxEqAbs(@as(f64, @floatFromInt(i)) / 3.0, beat, 1e-9);
}

test "arp plays: swing moves the odd steps and leaves every second step where it was" {
    var arp = Arpeggiator{};
    chord(&arp);
    arp.swing = 0.5;
    arp.step_beats = 0.5;
    var played = Played{};
    played.run(&arp, 0.0, 3.99, 0.011);
    var notes: [64]u8 = undefined;
    var beats: [64]f64 = undefined;
    const n = played.ons(&notes, &beats);
    try std.testing.expectEqual(@as(usize, 8), n);
    for (beats[0..n], 0..) |beat, i| {
        const straight = 0.5 * @as(f64, @floatFromInt(i));
        try std.testing.expectApproxEqAbs(if (i % 2 == 0) straight else straight + 0.125, beat, 1e-9);
    }
}

test "arp plays: how the time is cut into stretches changes nothing" {
    var reference: ?Played = null;
    // No stretch here holds more than a call gives out (MAX_EVENTS); a block
    // of the engine is the third of these.
    for ([_]f64{ 0.25, 0.0625, 128.0 * 120.0 / 60.0 / 48000.0, 0.000731 }) |stretch| {
        var arp = Arpeggiator{};
        chord(&arp);
        arp.mode = .up_down;
        arp.octaves = 3;
        arp.swing = 0.3;
        arp.ratchet_count = 2;
        arp.gate = 0.6;
        arp.step_beats = 1.0 / 3.0;
        var played = Played{};
        played.run(&arp, 0.0, 4.0, stretch);
        if (reference) |first| {
            try std.testing.expectEqual(first.count, played.count);
            for (first.events[0..first.count], played.events[0..played.count]) |a, b| {
                try std.testing.expectEqual(a.note, b.note);
                try std.testing.expectEqual(a.on, b.on);
                try std.testing.expectApproxEqAbs(a.beat, b.beat, 1e-9);
            }
        } else reference = played;
    }
    try std.testing.expect(reference.?.count > 40);
}

test "arp plays: keys up ends the sounding note, the next key starts anew and at once" {
    var arp = Arpeggiator{};
    chord(&arp);
    var played = Played{};
    played.run(&arp, 0.0, 0.6, 0.01);
    arp.note_off(60);
    arp.note_off(64);
    arp.note_off(67);
    played.run(&arp, 0.6, 1.0, 0.01);
    var open: i32 = 0;
    for (played.events[0..played.count]) |event| open += if (event.on) 1 else -1;
    try std.testing.expectEqual(@as(i32, 0), open);
    try std.testing.expect(!arp.running);

    arp.note_on(72, 100);
    var again = Played{};
    again.run(&arp, 1.37, 1.6, 0.01);
    try std.testing.expect(again.count >= 1);
    try std.testing.expect(again.events[0].on);
    try std.testing.expectEqual(@as(u8, 72), again.events[0].note);
    try std.testing.expectApproxEqAbs(1.37, again.events[0].beat, 1e-9);
}

test "arp plays: probability 0 plays nothing, probability 0.5 about half" {
    var arp = Arpeggiator{};
    chord(&arp);
    arp.probability = 0.0;
    var played = Played{};
    played.run(&arp, 0.0, 8.0, 0.01);
    try std.testing.expectEqual(@as(usize, 0), played.count);

    var half = Arpeggiator{};
    chord(&half);
    half.probability = 0.5;
    half.step_beats = 0.125;
    var some = Played{};
    some.run(&half, 0.0, 12.0, 0.01); // 96 steps
    var notes: [128]u8 = undefined;
    var beats: [128]f64 = undefined;
    const n = some.ons(&notes, &beats);
    try std.testing.expect(n > 30 and n < 66);
}

test "arp plays: over 4096 steps a probability plays its share, and the random order each key as often, also twice in a row" {
    const STEPS = 4096;
    // Five standard deviations of a fair draw are 0.039 at a half.
    const OFF = 0.04;
    var held = true;
    for ([_]f32{ 0.25, 0.5, 0.75, 1.0 }) |probability| {
        var arp = Arpeggiator{};
        chord(&arp);
        arp.probability = probability;
        arp.mode = if (probability == 1.0) .random else .up;
        arp.step_beats = 0.125;
        var played: usize = 0;
        var again: usize = 0;
        var keys: [128]usize = @splat(0);
        var last: u8 = 0;
        var out: [Arpeggiator.MAX_EVENTS]Arpeggiator.TimedEvent = undefined;
        for (0..STEPS) |step| {
            // A stretch that begins and ends between two steps.
            const middle = (@as(f64, @floatFromInt(step)) - 0.5) * arp.step_beats;
            for (out[0..arp.advance(@max(middle, 0.0), middle + arp.step_beats, &out)]) |event| if (event.on) {
                played += 1;
                again += @intFromBool(event.note == last);
                keys[event.note] += 1;
                last = event.note;
            };
        }
        const share = @as(f64, @floatFromInt(played)) / STEPS;
        const fair = @abs(share - probability) <= @as(f64, if (probability == 1.0) 0.0 else OFF);
        if (!fair) std.debug.print("  a probability of {d:.2} played {d:.3} of the steps\n", .{ probability, share });
        held = held and fair;
        if (arp.mode != .random) continue;
        for ([_]usize{ keys[60], keys[64], keys[67], again }) |n| {
            try std.testing.expectApproxEqAbs(1.0 / 3.0, @as(f64, @floatFromInt(n)) / STEPS, OFF);
        }
    }
    try std.testing.expect(held);
}

test "arp plays: a note above the keyboard comes down by octaves" {
    var arp = Arpeggiator{};
    arp.note_on(120, 100);
    arp.octaves = 3;
    var played = Played{};
    played.run(&arp, 0.0, 1.49, 0.01);
    var notes: [16]u8 = undefined;
    var beats: [16]f64 = undefined;
    const n = played.ons(&notes, &beats);
    try std.testing.expectEqualSlices(u8, &.{ 120, 120, 120 }, notes[0..n]);
}

test "benchmark: arpeggiator advance, one block of the engine" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;
    var arp = Arpeggiator{};
    chord(&arp);
    arp.octaves = 3;
    arp.ratchet_count = 4;
    arp.swing = 0.3;
    arp.step_beats = 0.125; // thirty-seconds with four ratchets: as busy as it gets
    const span = 128.0 * 300.0 / 60.0 / 48000.0; // a block at 300 bpm
    var out: [Arpeggiator.MAX_EVENTS]Arpeggiator.TimedEvent = undefined;
    var at: f64 = 0.0;
    var notes: usize = 0;
    const iterations: u64 = if (strict) 2_000_000 else 20_000;
    var timer = std.time.Timer.start() catch unreachable;
    for (0..iterations) |_| {
        notes += arp.advance(at, at + span, &out);
        at += span;
    }
    const ns = timer.read() / iterations;
    std.mem.doNotOptimizeAway(notes);
    // Measured on the appliance: 8 ns a block in three runs (thirty-seconds
    // with four ratchets at 300 bpm, a note in most blocks). The budget is
    // twelve times that; a block has 2.7 ms.
    const budget: u64 = if (strict) 100 else 50_000;
    const pass = ns < budget;
    std.debug.print("\n[WP-073] arpeggiator advance: {}ns/block with {} events in {} blocks (budget: {}ns) {s}\n", .{ ns, notes, iterations, budget, if (pass) "PASS" else "<<< FAIL >>>" });
    if (strict) try std.testing.expect(pass);
}

test "synced to the host: the first key sounds at once, the next step and all after lie on the grid of the timeline (#537)" {
    var a: Arpeggiator = .{};
    a.mode = .up;
    a.octaves = 1;
    a.step_beats = 0.25;
    a.ratchet_count = 1;
    a.gate = 0.5;
    a.probability = 1.0;
    a.synced = true;
    a.note_on(60, 100);
    var out: [Arpeggiator.MAX_EVENTS]Arpeggiator.TimedEvent = undefined;
    var ons: [8]f64 = undefined;
    var n_on: usize = 0;
    var beat: f64 = 10.13; // a key pressed between two sixteenths
    while (n_on < ons.len) {
        const count = a.advance(beat, beat + 0.05, &out);
        for (out[0..count]) |e| {
            if (e.on and n_on < ons.len) {
                ons[n_on] = e.beat;
                n_on += 1;
            }
        }
        beat += 0.05;
    }
    try std.testing.expectApproxEqAbs(@as(f64, 10.13), ons[0], 1e-9);
    for (ons[1..], 0..) |b, k| try std.testing.expectApproxEqAbs(10.25 + 0.25 * @as(f64, @floatFromInt(k)), b, 1e-9);
}

test "synced to the host: a jump of the timeline ends the note and plays on from the grid, not where the old count stood (#537)" {
    var a: Arpeggiator = .{};
    a.mode = .up;
    a.octaves = 1;
    a.step_beats = 0.5;
    a.ratchet_count = 1;
    a.gate = 0.9;
    a.probability = 1.0;
    a.synced = true;
    a.note_on(60, 100);
    a.note_on(64, 100);
    var out: [Arpeggiator.MAX_EVENTS]Arpeggiator.TimedEvent = undefined;
    _ = a.advance(16.0, 16.3, &out); // plays from 16.0, a note sounds
    // The loop comes round: the timeline is at 8.0 now.
    a.relocate(8.0);
    const count = a.advance(8.0, 8.05, &out);
    // The sounding note ends and the next step plays at 8.0 (on the grid).
    var off = false;
    var on_at: ?f64 = null;
    for (out[0..count]) |e| {
        if (!e.on) off = true;
        if (e.on) on_at = e.beat;
    }
    try std.testing.expect(off);
    try std.testing.expectApproxEqAbs(@as(f64, 8.0), on_at.?, 1e-9);
    // Into the middle of a step: the next one waits for the grid.
    a.relocate(9.1);
    const c2 = a.advance(9.1, 9.45, &out);
    for (out[0..c2]) |e| try std.testing.expect(!e.on);
    const c3 = a.advance(9.45, 9.55, &out);
    var on2: ?f64 = null;
    for (out[0..c3]) |e| {
        if (e.on) on2 = e.beat;
    }
    try std.testing.expectApproxEqAbs(@as(f64, 9.5), on2.?, 1e-9);
}

test "next event: the start at once, then the note-off of a step before the next step (#537)" {
    var a: Arpeggiator = .{};
    a.mode = .up;
    a.octaves = 1;
    a.step_beats = 0.5;
    a.ratchet_count = 1;
    a.gate = 0.5;
    a.probability = 1.0;
    try std.testing.expect(a.next_event_beat() == null);
    a.note_on(60, 100);
    try std.testing.expect(a.next_event_beat().? == -std.math.inf(f64));
    var out: [Arpeggiator.MAX_EVENTS]Arpeggiator.TimedEvent = undefined;
    try std.testing.expectEqual(@as(usize, 1), a.advance(2.0, 2.001, &out));
    try std.testing.expectApproxEqAbs(@as(f64, 2.25), a.next_event_beat().?, 1e-12);
    try std.testing.expectEqual(@as(usize, 1), a.advance(2.001, 2.3, &out)); // the off
    try std.testing.expectApproxEqAbs(@as(f64, 2.5), a.next_event_beat().?, 1e-12);
}
