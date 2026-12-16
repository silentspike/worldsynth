//! Takes the offset out of a layer whose filters are driven, behind the sum
//! of its voices and in front of its effects.
//!
//! The drive's soft clip turns a wave whose halves differ into one with a
//! mean: two bass sounds at -16 to -18 LUFS left the plugin with -46 and
//! -48 dBFS of offset, up to -39 within the first half second, and -81 and
//! -80 with the drive at 0. An offset takes room from everything behind it
//! and jumps when the voice ends. It is made by every filter type, and it
//! differs from voice to voice; taking it out is linear, so once for a
//! layer does what once for each voice would.
//!
//! The distortion and the reverb have a blocker of their own for what they
//! make and take in.
//!
//! It asks the two drive parameters whether a filter is driven, and the
//! bypass whether one is in the signal at all. A modulation that drives a
//! filter whose parameter is 0 has to be asked in `driven` too.

const std = @import("std");
const param = @import("param.zig");
const dc_block = @import("../dsp/utilities/dc_block.zig");

/// The corner, as in the distortion and the reverb: 0.14 dB at A0.
const HZ: f32 = 5.0;
/// -120 dBFS: what is left of the offset may stop here.
const SILENT: f32 = 1e-6;

const Pair = @Vector(2, f32);

pub const DrivenOffset = struct {
    /// At work. Asleep, the layer passes untouched, bit for bit.
    awake: bool = false,
    x_before: Pair = @splat(0.0),
    y_before: Pair = @splat(0.0),

    /// One block of the layer's bus; `sounding`: a voice is in it. Once at
    /// work it stays so until the voices are gone and what it still gives
    /// has died away: let go under a held note, the offset would come back
    /// in one step, and cut off behind the last one it would end in one.
    pub fn run(self: *DrivenOffset, snap: *const param.ParamSnapshot, left: []f32, right: []f32, sounding: bool, sample_rate: f32) void {
        if (left.len == 0) return;
        if (!self.awake) {
            if (!sounding or !driven(snap)) return;
            // It starts on the sound as it stands and lets the offset go
            // from there: no step when the drive is turned up under a note.
            self.awake = true;
            self.x_before = .{ left[0], right[0] };
            self.y_before = self.x_before;
        }
        const keep: Pair = @splat(dc_block.keep_for(HZ, sample_rate));
        for (left, right) |*l, *r| {
            const y = dc_block.step(Pair, .{ l.*, r.* }, &self.x_before, &self.y_before, keep);
            l.* = y[0];
            r.* = y[1];
        }
        // Written so that a sample that is no number, which would stay in
        // the loop for good, ends it as well.
        const gives = @reduce(.Add, @abs(self.y_before));
        if (!(gives < std.math.inf(f32)) or (!sounding and gives < SILENT)) self.* = .{};
    }

    fn driven(snap: *const param.ParamSnapshot) bool {
        // Bypassed, no filter is computed (the threshold is the engine's).
        if (snap.values[@intFromEnum(param.ParamID.filter_bypass)] > 0.5) return false;
        return snap.values[@intFromEnum(param.ParamID.filter_drive)] > 0.0 or
            snap.values[@intFromEnum(param.ParamID.filter2_drive)] > 0.0;
    }
};

test "filter offset: the drive turned up under a note takes the offset out without a step, and it stays out when the drive goes; so does the bypass of a driven filter" {
    try turned_under_a_note(.filter_drive, 0.0, 0.4);
    try turned_under_a_note(.filter_bypass, 1.0, 0.0);
}

/// `control` turned from `out` to `in` under a note and back again. The
/// filter is driven with `in` alone.
fn turned_under_a_note(control: param.ParamID, out: f64, in: f64) !void {
    var snap = param.ParamSnapshot.init_defaults();
    snap.values[@intFromEnum(param.ParamID.filter_drive)] = 0.4;
    var offset: DrivenOffset = .{};
    // A tone on an offset of 0.25, 200 blocks each: not driven, driven, not driven again.
    var largest_step: f32 = 0.0;
    var last: f32 = 0.25;
    var mean: [3]f64 = .{0.0} ** 3;
    var left: [128]f32 = undefined;
    var right: [128]f32 = undefined;
    for (0..600) |block| {
        const part = block / 200;
        snap.values[@intFromEnum(control)] = if (part == 1) in else out;
        for (&left, &right, 0..) |*l, *r, i| {
            const t: f32 = @floatFromInt((block * 128 + i) % 480);
            l.* = 0.25 + 0.2 * @sin(2.0 * std.math.pi * t / 480.0);
            r.* = -l.*;
        }
        const asked = left;
        offset.run(&snap, &left, &right, true, 48000.0);
        if (part == 0) try std.testing.expectEqualSlices(f32, &asked, &left);
        for (left, right) |l, r| {
            largest_step = @max(largest_step, @abs(l - last));
            last = l;
            try std.testing.expectEqual(-l, r);
            // The last 75 blocks of each part: 20 periods of the tone.
            if (block % 200 >= 125) mean[part] += l / (75.0 * 128.0);
        }
    }
    std.debug.print("\n{s}, offset of a tone on 0.25: not driven {d:.4}, driven {d:.6}, let go {d:.6}; largest step {d:.5}\n", .{ @tagName(control), mean[0], mean[1], mean[2], largest_step });
    try std.testing.expectApproxEqAbs(0.25, mean[0], 1e-4);
    try std.testing.expect(@abs(mean[1]) < 1e-3 and @abs(mean[2]) < 1e-3);
    // The tone's own steepest step, 0.4 sin(pi / 480) = 0.002618, and that of the
    // offset as it falls, 0.25 * 2 pi * HZ / 48000 = 0.000164.
    try std.testing.expect(largest_step < 0.0028);

    // The voices end: it gives its rest, without a step, and sleeps. The next sound passes untouched.
    var blocks: usize = 0;
    while (offset.awake) : (blocks += 1) {
        try std.testing.expect(blocks < 400);
        @memset(&left, 0.0);
        @memset(&right, 0.0);
        offset.run(&snap, &left, &right, false, 48000.0);
        last = left[127];
    }
    try std.testing.expect(blocks > 10 and @abs(last) < SILENT);
    left = .{0.25} ** 128;
    right = left;
    offset.run(&snap, &left, &right, true, 48000.0);
    try std.testing.expectEqualSlices(f32, &(.{0.25} ** 128), &left);
}

test "filter offset: the lowest key of a piano loses at most 0.2 dB" {
    var snap = param.ParamSnapshot.init_defaults();
    snap.values[@intFromEnum(param.ParamID.filter_drive)] = 0.4;
    for ([_]f32{ 44100.0, 48000.0, 96000.0 }) |rate| {
        var offset: DrivenOffset = .{};
        var before: f64 = 0.0;
        var after: f64 = 0.0;
        // A0 over two seconds, the second of them measured.
        const frames: usize = @intFromFloat(rate);
        var left: [1]f32 = undefined;
        var right: [1]f32 = undefined;
        for (0..2 * frames) |i| {
            left[0] = @floatCast(0.5 * @sin(2.0 * std.math.pi * 27.5 * @as(f64, @floatFromInt(i)) / rate));
            right = left;
            if (i >= frames) before += @as(f64, left[0]) * left[0];
            offset.run(&snap, &left, &right, true, rate);
            if (i >= frames) after += @as(f64, left[0]) * left[0];
        }
        const lost_db = 10.0 * @log10(before / after);
        std.debug.print("\nA0 (27.5 Hz) at {d:.0} Hz: {d:.3} dB lower", .{ rate, lost_db });
        try std.testing.expect(lost_db < 0.2 and lost_db > 0.05);
    }
    std.debug.print("\n", .{});
}

test "filter offset: a sample that is no number does not stay" {
    var snap = param.ParamSnapshot.init_defaults();
    snap.values[@intFromEnum(param.ParamID.filter2_drive)] = 0.5;
    var offset: DrivenOffset = .{};
    var left = [_]f32{std.math.nan(f32)} ** 4;
    var right = [_]f32{0.0} ** 4;
    offset.run(&snap, &left, &right, true, 48000.0);
    left = .{ 0.1, 0.1, 0.1, 0.1 };
    right = left;
    offset.run(&snap, &left, &right, true, 48000.0);
    for (left) |l| try std.testing.expect(std.math.isFinite(l));
}
