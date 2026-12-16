//! What goes into the live source of a layer (the ring the granular and the
//! spectral oscillator play from). A pause leaves the last sound standing, so
//! that they have something to play; the soft places of a sound belong to it,
//! every zero crossing has some.

const std = @import("std");

/// Under this a sample is silent: -100 dB of full scale.
const SILENT: f32 = 1e-5;
/// Silence longer than this is a pause, 62.5 ms: half a period of the lowest
/// MIDI note, 8.18 Hz, is 61.2 ms, and no wave without a mean stays at zero
/// for longer between two of its halves.
const PAUSE_S: f32 = 1.0 / 16.0;
/// Room for that at 192 kHz; at a higher rate a pause begins earlier.
const ROOM = 12_000;

pub const LiveRecorder = struct {
    /// Silent samples since the last one that was heard, kept until it is
    /// known whether the sound goes on.
    waiting: [ROOM]f32 = undefined,
    count: u32 = 0,

    /// `mono` goes into `ring` at `at`, which goes on and round; true when it
    /// came round.
    pub fn take(self: *LiveRecorder, ring: []f32, at: *u32, sample_rate: f32, left: []const f32, right: []const f32) bool {
        const pause = pause_of(sample_rate);
        var round = false;
        for (left, right) |l, r| {
            const mono = 0.5 * (l + r);
            // Infinite or no number: silence. In the ring it would be played
            // for seconds.
            const finite = std.math.isFinite(mono);
            if (!finite or @abs(mono) <= SILENT) {
                if (self.count < pause) self.waiting[self.count] = if (finite) mono else 0.0;
                self.count +|= 1;
                continue;
            }
            // After a pause one silent sample stays between the two sounds:
            // each ends and begins at zero, as it was played.
            const kept = if (self.count < pause) self.count else 1;
            for (self.waiting[0..kept]) |x| round = push(ring, at, x) or round;
            self.count = 0;
            round = push(ring, at, mono) or round;
        }
        return round;
    }

    /// `frames` of silence that nobody worked out: as `take` of zeros.
    pub fn rest(self: *LiveRecorder, frames: usize, sample_rate: f32) void {
        const pause = pause_of(sample_rate);
        if (self.count < pause) @memset(self.waiting[self.count..@min(self.count + frames, pause)], 0.0);
        self.count +|= @intCast(frames);
    }

    fn pause_of(sample_rate: f32) u32 {
        return @intFromFloat(std.math.clamp(PAUSE_S * sample_rate, 1.0, ROOM));
    }

    fn push(ring: []f32, at: *u32, x: f32) bool {
        ring[at.*] = x;
        at.* += 1;
        if (at.* < ring.len) return false;
        at.* = 0;
        return true;
    }
};

test "live recorder: a soft tone goes in sample for sample, a pause does not" {
    const sr = 48_000.0;
    var ring = [_]f32{0.5} ** 40_000;
    var at: u32 = 0;
    var recorder = LiveRecorder{};
    // Ten times the level of silence, at the lowest note and at A4, in pieces
    // of a block and of no even length.
    for ([_]f64{ 8.175799, 440.0 }) |hz| {
        // After the first the silent sample that stays of a pause.
        const from = if (at == 0) at else at + 1;
        var tone: [12_000]f32 = undefined;
        for (&tone, 0..) |*x, i| x.* = @floatCast(1e-4 * @sin(std.math.tau * (hz * @as(f64, @floatFromInt(i)) / sr + 0.1)));
        var done: usize = 0;
        while (done < tone.len) {
            const n = @min(tone.len - done, if (done % 3 == 0) @as(usize, 128) else 97);
            try std.testing.expect(!recorder.take(&ring, &at, sr, tone[done..][0..n], tone[done..][0..n]));
            done += n;
        }
        // All but the silent ones at its very end, which still wait.
        try std.testing.expectEqual(tone.len, at - from + recorder.count);
        try std.testing.expectEqualSlices(f32, tone[0 .. at - from], ring[from..at]);
        // A second of silence: nothing goes in, what lay there stays.
        const silence = [_]f32{0.0} ** 48_000;
        try std.testing.expect(!recorder.take(&ring, &at, sr, &silence, &silence));
        try std.testing.expectEqual(tone.len, at - from + recorder.count - silence.len);
        for (ring[at..][0..4000]) |x| try std.testing.expectEqual(@as(f32, 0.5), x);
    }
    try std.testing.expectEqual(@as(f32, 0.0), ring[12_000]);
}

test "live recorder: a rest is the silence it stands for, however long" {
    const silence = [_]f32{0.0} ** 8_000;
    const sound = [_]f32{ 0.3, -0.2, 0.1 };
    // Within a pause (3000 samples at 48 kHz), over its end, and after it.
    for ([_]usize{ 0, 90, 2_990, 3_000, 7_900 }) |before| for ([_]usize{ 1, 10, 100 }) |frames| {
        var rings = [_][8_000]f32{.{0.5} ** 8_000} ** 2;
        var at = [_]u32{0} ** 2;
        for (&rings, &at, 0..) |*ring, *a, k| {
            var recorder = LiveRecorder{};
            // Bits of an old sound must not come up in the rest.
            @memset(&recorder.waiting, 0.7);
            _ = recorder.take(ring, a, 48_000.0, &sound, &sound);
            _ = recorder.take(ring, a, 48_000.0, silence[0..before], silence[0..before]);
            if (k == 0) _ = recorder.take(ring, a, 48_000.0, silence[0..frames], silence[0..frames]) else recorder.rest(frames, 48_000.0);
            _ = recorder.take(ring, a, 48_000.0, &sound, &sound);
        }
        try std.testing.expectEqual(at[0], at[1]);
        try std.testing.expectEqualSlices(f32, &rings[0], &rings[1]);
    };
}

test "live recorder: it goes round its ring and takes nothing that is infinite or no number" {
    var ring = [_]f32{0.0} ** 64;
    var at: u32 = 0;
    var recorder = LiveRecorder{};
    var x = [_]f32{0.25} ** 100;
    x[10] = std.math.nan(f32);
    // These three lie in the ring at the end.
    x[70] = std.math.nan(f32);
    x[80] = std.math.inf(f32);
    x[81] = -std.math.inf(f32);
    try std.testing.expect(recorder.take(&ring, &at, 48_000.0, &x, &x));
    try std.testing.expectEqual(@as(u32, 100 - 64), at);
    for (ring, 0..) |v, i| {
        const bad = i == 70 - 64 or i == 80 - 64 or i == 81 - 64;
        try std.testing.expectEqual(@as(f32, if (bad) 0.0 else 0.25), v);
    }
}
