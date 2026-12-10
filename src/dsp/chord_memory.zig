const std = @import("std");
const builtin = @import("builtin");

// ── Chord Memory (WP-075) ─────────────────────────────────────────
// Chord memory with learn mode and 7 preset chords. One key triggers
// a complete chord. Learn mode records intervals relative to root.
// Max 6 notes per chord (preallocated). Zero heap allocation.

pub const MAX_CHORD_NOTES: u8 = 6;

pub const ChordPreset = enum(u3) {
    major, // 0, 4, 7
    minor, // 0, 3, 7
    dom7, // 0, 4, 7, 10
    maj7, // 0, 4, 7, 11
    min7, // 0, 3, 7, 10
    sus4, // 0, 5, 7
    sus2, // 0, 2, 7
};

const preset_intervals = [7][MAX_CHORD_NOTES]i8{
    .{ 0, 4, 7, 0, 0, 0 }, // major
    .{ 0, 3, 7, 0, 0, 0 }, // minor
    .{ 0, 4, 7, 10, 0, 0 }, // dom7
    .{ 0, 4, 7, 11, 0, 0 }, // maj7
    .{ 0, 3, 7, 10, 0, 0 }, // min7
    .{ 0, 5, 7, 0, 0, 0 }, // sus4
    .{ 0, 2, 7, 0, 0, 0 }, // sus2
};

const preset_counts = [7]u8{ 3, 3, 4, 4, 4, 3, 3 };

pub const ChordMemory = struct {
    const Self = @This();

    offsets: [MAX_CHORD_NOTES]i8 = .{ 0, 0, 0, 0, 0, 0 },
    note_count: u8 = 1,
    is_learning: bool = false,
    learn_root: u8 = 0,

    /// Start learning a new chord. The first note becomes the root.
    pub fn learn_start(self: *Self) void {
        self.is_learning = true;
        self.note_count = 0;
        self.learn_root = 0;
        self.offsets = .{ 0, 0, 0, 0, 0, 0 };
    }

    /// Add a note during learn mode. First note becomes root, subsequent
    /// notes are stored as intervals relative to root. Max 6 notes.
    pub fn learn_note(self: *Self, note: u8) void {
        if (!self.is_learning) return;
        if (self.note_count >= MAX_CHORD_NOTES) return;

        if (self.note_count == 0) {
            // First note = root.
            self.learn_root = note;
            self.offsets[0] = 0;
        } else {
            // Store interval relative to root.
            const offset = @as(i8, @intCast(@as(i16, note) - @as(i16, self.learn_root)));
            self.offsets[self.note_count] = offset;
        }
        self.note_count += 1;
    }

    /// Stop learning. Chord is now stored.
    pub fn learn_stop(self: *Self) void {
        self.is_learning = false;
        if (self.note_count == 0) {
            self.note_count = 1; // at minimum, root only
            self.offsets[0] = 0;
        }
    }

    /// Load a preset chord.
    pub fn set_preset(self: *Self, preset: ChordPreset) void {
        const idx = @intFromEnum(preset);
        self.offsets = preset_intervals[idx];
        self.note_count = preset_counts[idx];
        self.is_learning = false;
    }

    /// Apply chord to a root note. Returns array of MIDI notes.
    /// Only the first `note_count` entries are valid.
    pub fn apply(self: *const Self, root: u8) [MAX_CHORD_NOTES]u8 {
        var result: [MAX_CHORD_NOTES]u8 = .{0} ** MAX_CHORD_NOTES;
        for (0..self.note_count) |i| {
            const raw = @as(i16, root) + @as(i16, self.offsets[i]);
            result[i] = @intCast(std.math.clamp(raw, 0, 127));
        }
        return result;
    }

    /// Get the number of valid notes in the chord.
    pub fn count(self: *const Self) u8 {
        return self.note_count;
    }
};

// ── Tests ──────────────────────────────────────────────────────────

test "AC-1: Learn C-E-G then apply(D4) gives D-F#-A" {
    var t = try std.time.Timer.start();

    var cm = ChordMemory{};
    cm.learn_start();
    cm.learn_note(60); // C4 = root
    cm.learn_note(64); // E4 = +4
    cm.learn_note(67); // G4 = +7
    cm.learn_stop();

    try std.testing.expectEqual(@as(u8, 3), cm.note_count);
    try std.testing.expectEqual(@as(i8, 0), cm.offsets[0]);
    try std.testing.expectEqual(@as(i8, 4), cm.offsets[1]);
    try std.testing.expectEqual(@as(i8, 7), cm.offsets[2]);

    // Apply to D4 (62) → D4(62), F#4(66), A4(69).
    const chord = cm.apply(62);
    try std.testing.expectEqual(@as(u8, 62), chord[0]);
    try std.testing.expectEqual(@as(u8, 66), chord[1]);
    try std.testing.expectEqual(@as(u8, 69), chord[2]);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-075] AC-1: Learn C-E-G → apply(D4) = D-F#-A PASS [{d:.2}ms]\n", .{elapsed});
}

test "AC-2: Preset Major on C gives C-E-G" {
    var t = try std.time.Timer.start();

    var cm = ChordMemory{};
    cm.set_preset(.major);

    const chord = cm.apply(60); // C4
    try std.testing.expectEqual(@as(u8, 60), chord[0]); // C4
    try std.testing.expectEqual(@as(u8, 64), chord[1]); // E4
    try std.testing.expectEqual(@as(u8, 67), chord[2]); // G4
    try std.testing.expectEqual(@as(u8, 3), cm.note_count);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-075] AC-2: Preset Major PASS [{d:.2}ms]\n", .{elapsed});
}

test "AC-3: apply() returns correct MIDI notes" {
    var t = try std.time.Timer.start();

    var cm = ChordMemory{};
    cm.set_preset(.dom7);
    const chord = cm.apply(48); // C3 dom7
    try std.testing.expectEqual(@as(u8, 48), chord[0]); // C3
    try std.testing.expectEqual(@as(u8, 52), chord[1]); // E3
    try std.testing.expectEqual(@as(u8, 55), chord[2]); // G3
    try std.testing.expectEqual(@as(u8, 58), chord[3]); // Bb3
    try std.testing.expectEqual(@as(u8, 4), cm.note_count);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-075] AC-3: apply() PASS [{d:.2}ms]\n", .{elapsed});
}

test "AC-N1: Root 120 + offset 12 clamped to 127" {
    var t = try std.time.Timer.start();

    var cm = ChordMemory{};
    cm.learn_start();
    cm.learn_note(60); // root
    cm.learn_note(72); // +12
    cm.learn_stop();

    const chord = cm.apply(120);
    try std.testing.expectEqual(@as(u8, 120), chord[0]); // root
    try std.testing.expectEqual(@as(u8, 127), chord[1]); // 120+12=132 → clamped 127

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-075] AC-N1: Clamp PASS [{d:.2}ms]\n", .{elapsed});
}

test "all_presets: 7 presets have correct intervals" {
    var t = try std.time.Timer.start();

    const expected_notes = [7][4]u8{
        .{ 60, 64, 67, 0 }, // major: C E G
        .{ 60, 63, 67, 0 }, // minor: C Eb G
        .{ 60, 64, 67, 70 }, // dom7: C E G Bb
        .{ 60, 64, 67, 71 }, // maj7: C E G B
        .{ 60, 63, 67, 70 }, // min7: C Eb G Bb
        .{ 60, 65, 67, 0 }, // sus4: C F G
        .{ 60, 62, 67, 0 }, // sus2: C D G
    };

    const presets = [_]ChordPreset{ .major, .minor, .dom7, .maj7, .min7, .sus4, .sus2 };
    for (presets, 0..) |p, pi| {
        var cm = ChordMemory{};
        cm.set_preset(p);
        const chord = cm.apply(60);
        for (0..cm.note_count) |i| {
            try std.testing.expectEqual(expected_notes[pi][i], chord[i]);
        }
    }

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-075] all_presets PASS [{d:.2}ms]\n", .{elapsed});
}

test "learn_max: 7th note ignored" {
    var t = try std.time.Timer.start();

    var cm = ChordMemory{};
    cm.learn_start();
    for (0..8) |i| {
        cm.learn_note(@intCast(60 + i));
    }
    cm.learn_stop();

    try std.testing.expectEqual(@as(u8, MAX_CHORD_NOTES), cm.note_count);

    const elapsed = @as(f64, @floatFromInt(t.read())) / 1_000_000.0;
    std.debug.print("\n[WP-075] learn_max PASS [{d:.2}ms]\n", .{elapsed});
}

test "benchmark: chord memory latency" {
    const strict = builtin.mode == .ReleaseFast or builtin.mode == .ReleaseSmall;

    var cm = ChordMemory{};
    cm.set_preset(.dom7);

    // Benchmark: Chord lookup.
    const iters: usize = if (strict) 100_000 else 10_000;
    var timer = try std.time.Timer.start();

    for (0..iters) |i| {
        const root: u8 = @intCast(i % 128);
        const chord = cm.apply(root);
        std.mem.doNotOptimizeAway(&chord);
    }

    const ns_lookup = timer.read() / iters;
    const budget_lookup: u64 = if (strict) 200 else 10_000;
    const pass_lookup = ns_lookup < budget_lookup;

    // Benchmark: Learn cycle.
    timer = try std.time.Timer.start();

    for (0..iters) |_| {
        cm.learn_start();
        cm.learn_note(60);
        cm.learn_note(64);
        cm.learn_note(67);
        cm.learn_stop();
        std.mem.doNotOptimizeAway(&cm);
    }

    const ns_learn = timer.read() / iters;
    const budget_learn: u64 = if (strict) 1000 else 50_000;
    const pass_learn = ns_learn < budget_learn;

    // Benchmark: Generate (apply with 6 notes).
    cm.set_preset(.dom7);
    timer = try std.time.Timer.start();

    for (0..iters) |i| {
        const root: u8 = @intCast(i % 128);
        const chord = cm.apply(root);
        std.mem.doNotOptimizeAway(&chord);
    }

    const ns_gen = timer.read() / iters;
    const budget_gen: u64 = if (strict) 300 else 15_000;
    const pass_gen = ns_gen < budget_gen;

    std.debug.print("\n[WP-075] benchmark: lookup={}ns (budget: {}ns) {s}, learn={}ns (budget: {}ns) {s}, gen={}ns (budget: {}ns) {s}\n", .{
        ns_lookup, budget_lookup, if (pass_lookup) "PASS" else "<<< FAIL >>>",
        ns_learn,  budget_learn,  if (pass_learn) "PASS" else "<<< FAIL >>>",
        ns_gen,    budget_gen,    if (pass_gen) "PASS" else "<<< FAIL >>>",
    });

    if (strict) {
        try std.testing.expect(pass_lookup);
        try std.testing.expect(pass_learn);
        try std.testing.expect(pass_gen);
    }
}
