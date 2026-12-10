// ── Grain scope (#540) ──────────────────────────────────────────────
//
// The grains the granular engine plays, for the UI's grain cloud. The cloud
// drew made-up grains: positions, sizes and pans that were sine functions
// of time and of their number, whether a note played or not.
//
// As the oscillator scopes (osc_scope.zig): the one reader (the metering
// thread) asks for a picture (`want`); the audio thread, at the end of its
// next block, writes the sounding grains of the newest note's granular
// oscillator into the picture and says it is ready; the reader takes it and
// asks for the next. Without a reader nothing is written.
//
// A grain as the cloud draws it: where in the source it reads now (0 to 1,
// "time"), its pitch as octaves from the note (-2 to 2 shown), its pan (-1
// left to 1 right) and how loud its window is now (0 to 1).

const std = @import("std");
const granular = @import("../dsp/engines/granular.zig");
const voice = @import("../dsp/voice.zig");

pub const MAX_GRAINS: usize = granular.MAX_GRAINS;

pub const Grain = extern struct {
    /// Where in the source the grain reads now, 0 to 1.
    position: f32,
    /// Octaves from the note (log2 of its playback ratio).
    octaves: f32,
    /// -1 left, 1 right.
    pan: f32,
    /// The level of its window now, 0 to 1.
    level: f32,
};

pub const GrainScope = struct {
    /// The reader asks for a picture.
    want: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// A picture is written and not taken.
    ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    count: u32 = 0,
    grains: [MAX_GRAINS]Grain = undefined,

    /// The audio thread: is a picture asked for (and the last one taken)?
    pub fn wanted(self: *const GrainScope) bool {
        return self.want.load(.acquire) and !self.ready.load(.acquire);
    }

    /// The audio thread: the grains of one granular engine as the picture.
    pub fn capture(self: *GrainScope, engine: ?*const granular.GranularEngine) void {
        var n: u32 = 0;
        if (engine) |gran| {
            const len: f32 = @floatFromInt(@max(gran.source_len, 1));
            var mask = gran.active_mask;
            while (mask != 0) : (mask &= mask - 1) {
                const slot: usize = @ctz(mask);
                const t = gran.phase[slot] * gran.inv_dur[slot];
                const read = gran.start_pos[slot] + gran.phase[slot] * gran.pitch[slot];
                const pitch = @max(gran.pitch[slot], 1e-6);
                self.grains[n] = .{
                    .position = @mod(read, len) / len,
                    .octaves = std.math.log2(pitch),
                    .pan = gran.gain_r[slot] - gran.gain_l[slot],
                    .level = if (std.math.isFinite(t)) granular.GranularEngine.window_value(t, gran.window[slot]) else 0.0,
                };
                n += 1;
            }
        }
        self.count = n;
        self.want.store(false, .release);
        self.ready.store(true, .release);
    }

    /// The audio thread: the picture of the newest note's granular
    /// oscillator (the first of its three that has grains), or an empty one.
    /// `eng` is the engine (its voice pool and granular pool).
    pub fn capture_from(self: *GrainScope, eng: anytype) void {
        var age: u32 = std.math.maxInt(u32);
        var found: ?usize = null;
        for (&eng.voice_pool.hot, &eng.voice_pool.cold, 0..) |*hot, *cold, ci| {
            for (0..voice.CHUNK_SIZE) |si| {
                if (hot.active[si] and cold.age[si] < age) {
                    age = cold.age[si];
                    found = ci * voice.CHUNK_SIZE + si;
                }
            }
        }
        const v = found orelse return self.capture(null);
        for (&eng.granular_pool[v]) |*gran| {
            if (gran.active_mask != 0) return self.capture(gran);
        }
        self.capture(null);
    }

    /// The reader: the last picture into `out` and the next asked for;
    /// null while none is ready.
    pub fn take(self: *GrainScope, out: *[MAX_GRAINS]Grain) ?u32 {
        if (!self.ready.load(.acquire)) {
            self.want.store(true, .release);
            return null;
        }
        const n = self.count;
        @memcpy(out[0..n], self.grains[0..n]);
        self.ready.store(false, .release);
        self.want.store(true, .release);
        return n;
    }
};

test "grain scope: the grains the engine plays, asked for and taken one picture at a time (#540)" {
    const source = try std.testing.allocator.create([granular.SOURCE_SIZE]f32);
    defer std.testing.allocator.destroy(source);
    @memset(source, 0.0);
    var gran = granular.GranularEngine.init(48000, source);
    gran.grain_rate = 200;
    for (0..4800) |_| _ = gran.process_sample();
    try std.testing.expect(gran.active_grain_count() > 0);

    var scope = GrainScope{};
    var out: [MAX_GRAINS]Grain = undefined;
    // Nothing asked for: nothing written, and the first take asks.
    try std.testing.expect(!scope.wanted());
    try std.testing.expectEqual(@as(?u32, null), scope.take(&out));
    try std.testing.expect(scope.wanted());

    scope.capture(&gran);
    try std.testing.expect(!scope.wanted());
    const n = scope.take(&out).?;
    try std.testing.expectEqual(gran.active_grain_count(), n);
    for (out[0..n]) |g| {
        try std.testing.expect(g.position >= 0.0 and g.position <= 1.0);
        try std.testing.expect(g.pan >= -1.0 and g.pan <= 1.0);
        try std.testing.expect(g.level >= 0.0 and g.level <= 1.0);
        try std.testing.expect(std.math.isFinite(g.octaves));
    }
    // Silence: an empty picture.
    scope.capture(null);
    try std.testing.expectEqual(@as(?u32, 0), scope.take(&out));
}
