//! What takes a constant out of a signal: a one-pole high-pass,
//! y = x - x_before + keep * y_before. The sidebands of ring and AM
//! modulation, a voice's mix, the oversampled warp, the distortion and the
//! reverb run on it, each with its own corner and state.

const std = @import("std");

/// One step, for a sample or a vector of them.
pub inline fn step(comptime T: type, x: T, x_before: *T, y_before: *T, keep: T) T {
    const y = x - x_before.* + keep * y_before.*;
    x_before.* = x;
    y_before.* = y;
    return y;
}

/// `keep` for a corner of `hz` at `sample_rate`, as the engine works it out.
pub inline fn keep_for(hz: f32, sample_rate: f32) f32 {
    return 1.0 - (2.0 * std.math.pi * hz / sample_rate);
}

test "dc_block: a constant goes, a tone stays" {
    var x: f32 = 0;
    var y: f32 = 0;
    const keep = keep_for(5.0, 48000.0);
    var last: f32 = 0;
    for (0..48000) |_| last = step(f32, 1.0, &x, &y, keep);
    try std.testing.expect(@abs(last) < 1e-3);
    x = 0;
    y = 0;
    var peak: f32 = 0;
    for (0..48000) |i| {
        const s: f32 = @floatCast(@sin(2.0 * std.math.pi * 1000.0 * @as(f64, @floatFromInt(i)) / 48000.0));
        const o = step(f32, s, &x, &y, keep);
        if (i > 24000) peak = @max(peak, @abs(o));
    }
    try std.testing.expect(peak > 0.999 and peak < 1.001);
}
