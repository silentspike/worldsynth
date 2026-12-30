//! What the monitor says about the sound of a running engine: gaps in it, and
//! sound where no voice plays. It goes sample by sample through what came out
//! and how many voices there were for it.
const std = @import("std");

pub const PlayWatch = struct {
    /// A millisecond: silence this long inside a sound is a stutter.
    gap: u32,
    /// Silent samples on end, and whether they are inside a sound: it was
    /// there before them, and voices have played all the way since.
    silent_run: u32 = 0,
    inside: bool = false,
    /// The last sample that was not silent.
    last: f32 = 0.0,

    stutters: u32 = 0,
    longest: u32 = 0,
    /// Samples in gaps inside a sound, whether it came back or not.
    silent_samples: u32 = 0,
    /// The loudest sample while no voice played, from `near` samples after
    /// the last one on (20 ms): until then the output still holds its end.
    noise: f32 = 0.0,
    near: u32,
    since_voice: u32 = std.math.maxInt(u32),

    /// Below this a sample is silent (-100 dBFS).
    const SILENT: f32 = 0.00001;
    /// A sound breaks off where the last sample before the silence is this
    /// loud (-80 dBFS). A note that dies away, slowly or within milliseconds,
    /// goes into the silence step by step: what stays under SILENT for a
    /// millisecond was hardly above it before.
    const BROKEN_OFF: f32 = 0.0001;

    pub fn init(sample_rate: u32) PlayWatch {
        return .{ .gap = sample_rate / 1000, .near = sample_rate / 50 };
    }

    pub fn sample(self: *PlayWatch, left: f32, right: f32, voices: bool) void {
        const level = @max(@abs(left), @abs(right));
        self.since_voice = if (voices) 0 else self.since_voice +| 1;
        if (self.since_voice > self.near) self.noise = @max(self.noise, level);
        if (level > SILENT) {
            if (self.inside and voices and self.silent_run >= self.gap) {
                self.stutters += 1;
                self.longest = @max(self.longest, self.silent_run);
            }
            self.silent_run = 0;
            self.inside = voices;
            self.last = level;
            return;
        }
        if (self.silent_run == 0 and self.last < BROKEN_OFF) self.inside = false;
        self.silent_run +|= 1;
        // With its last voice the sound is over: what is silent now is the
        // silence before the next note.
        self.inside = self.inside and voices;
        // A single one is where a wave goes through zero.
        if (self.inside and self.silent_run >= self.gap) self.silent_samples +|= if (self.silent_run == self.gap) self.gap else 1;
    }
};

fn play(watch: *PlayWatch, level: f32, voices: bool, samples: usize) void {
    for (0..samples) |_| watch.sample(level, -level, voices);
}

test "play watch: the silence before a note and between two notes is no stutter" {
    var w = PlayWatch.init(48000);
    play(&w, 0.0, false, 48000);
    // The voice is there before it sounds: a slow attack, a latency.
    play(&w, 0.0, true, 500);
    play(&w, 0.3, true, 4800);
    // Its release ends in silence, the voice ends, the next note comes.
    play(&w, 0.0, false, 9600);
    play(&w, 0.0, true, 500);
    play(&w, 0.3, true, 4800);
    try std.testing.expectEqual(@as(u32, 0), w.stutters);
    try std.testing.expectEqual(@as(u32, 0), w.silent_samples);
    try std.testing.expectEqual(@as(f32, 0.0), w.noise);
}

test "play watch: a note that dies away is no stutter, though its wave stays under the silence again and again" {
    for ([_]u32{ 44100, 48000, 96000, 192000 }) |rate| {
        var w = PlayWatch.init(rate);
        // 110 Hz from -6 to -120 dBFS in 2 s: at the end each half wave is
        // silent for milliseconds around its zeros.
        var longest: u32 = 0;
        var run: u32 = 0;
        for (0..2 * rate) |n| {
            const t = @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(rate));
            const x: f32 = @floatCast(0.5 * std.math.pow(f64, 10.0, -2.85 * t) * @sin(std.math.tau * 110.0 * t));
            run = if (@abs(x) > PlayWatch.SILENT) 0 else run + 1;
            if (t < 1.64) longest = @max(longest, run);
            w.sample(x, x, true);
        }
        try std.testing.expect(longest >= w.gap);
        try std.testing.expectEqual(@as(u32, 0), w.stutters);
        try std.testing.expectEqual(@as(u32, 0), w.silent_samples);
    }
}

test "play watch: a pluck that is gone within milliseconds under a held key is no stutter, however long it is silent" {
    for ([_]u32{ 44100, 48000, 96000, 192000 }) |rate| {
        // From -60 to -100 dBFS in 2 to 20 ms, on three pitches; the voice is
        // held for another second, then the next note comes.
        for ([_]f64{ 2.0, 5.0, 10.0, 20.0 }) |ms| for ([_]f64{ 55.0, 440.0, 3000.0 }) |hz| {
            var w = PlayWatch.init(rate);
            for (0..2) |_| {
                for (0..rate / 2) |n| {
                    const t = @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(rate));
                    const x: f32 = @floatCast(0.5 * std.math.pow(f64, 10.0, -2000.0 / ms * t) * @sin(std.math.tau * hz * t));
                    w.sample(x, x, true);
                }
            }
            try std.testing.expectEqual(@as(u32, 0), w.stutters);
            try std.testing.expectEqual(@as(u32, 0), w.silent_samples);
        };
    }
}

test "play watch: a gap of a millisecond inside a tone is a stutter, at every rate" {
    for ([_]u32{ 44100, 48000, 96000, 192000 }) |rate| {
        var w = PlayWatch.init(rate);
        play(&w, 0.3, true, 4800);
        play(&w, 0.0, true, rate / 1000 - 1);
        play(&w, 0.3, true, 4800);
        try std.testing.expectEqual(@as(u32, 0), w.stutters);
        play(&w, 0.0, true, rate / 1000);
        play(&w, 0.3, true, 4800);
        play(&w, 0.0, true, 3 * rate / 1000);
        play(&w, 0.3, true, 4800);
        try std.testing.expectEqual(@as(u32, 2), w.stutters);
        try std.testing.expectEqual(3 * rate / 1000, w.longest);
        try std.testing.expectEqual(rate / 1000 + 3 * rate / 1000, w.silent_samples);
    }
}

test "play watch: noise is what sounds while no voice plays, and a chord is none" {
    var w = PlayWatch.init(48000);
    play(&w, 0.5, true, 4800);
    try std.testing.expectEqual(@as(f32, 0.0), w.noise);
    // What the output still held of it.
    play(&w, 0.003, false, w.near);
    try std.testing.expectEqual(@as(f32, 0.0), w.noise);
    play(&w, 0.002, false, 100);
    play(&w, 0.5, true, 4800);
    try std.testing.expectEqual(@as(f32, 0.002), w.noise);
    try std.testing.expectEqual(@as(u32, 0), w.stutters);
}
